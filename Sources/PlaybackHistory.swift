import Foundation
import Observation
#if canImport(SwiftUI)
import SwiftUI
#endif

// MARK: - 播放历史模型

/// 一条本地播放历史。
///
/// 字段说明（后续「云盘首页继续观看」「播放列表自动下一集」都基于这组字段）：
/// - `pickcode`  115 文件唯一标识，与 `API115.DirectFile.pickcode`、`PlayerTarget.pickcode` 同值
/// - `fileName`  播放时传给 `LocalPlayerView(title:)` 的文件名；旧数据/未知时为空字符串
/// - `position`  上次保存的播放位置（秒），退出 / 暂停 / 每 5 秒 / 拖动进度后写入
/// - `duration`  最近一次已知的总时长（秒）；0 表示未知
/// - `updatedAt` 最后一次写入时间（排序 + 30 天清理用）
/// - `completed` 是否已看完（播放结束，或播到距离结尾 30 秒以内）
struct PlaybackHistoryEntry: Codable, Identifiable, Hashable, Sendable {
    var pickcode: String
    var fileName: String
    var position: Double
    var duration: Double
    var updatedAt: Date
    var completed: Bool

    var id: String { pickcode }

    init(pickcode: String,
         fileName: String = "",
         position: Double = 0,
         duration: Double = 0,
         updatedAt: Date = Date(),
         completed: Bool = false) {
        self.pickcode = pickcode
        self.fileName = fileName
        self.position = position
        self.duration = duration
        self.updatedAt = updatedAt
        self.completed = completed
    }

    // 容忍旧版本 / 未来版本缺少字段的数据
    private enum CodingKeys: String, CodingKey {
        case pickcode, fileName, position, duration, updatedAt, completed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pickcode = try container.decode(String.self, forKey: .pickcode)
        fileName = try container.decodeIfPresent(String.self, forKey: .fileName) ?? ""
        position = try container.decodeIfPresent(Double.self, forKey: .position) ?? 0
        duration = try container.decodeIfPresent(Double.self, forKey: .duration) ?? 0
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        completed = try container.decodeIfPresent(Bool.self, forKey: .completed) ?? false
    }

    /// 展示用标题
    var title: String {
        fileName.isEmpty ? "未知文件" : fileName
    }

    /// 观看进度 0...1，已看完视为 1
    var progress: Double {
        if completed { return 1 }
        guard duration > 0, position.isFinite else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    /// 是否值得「继续观看」：没看完、位置有效、不在结尾 20 秒内
    var canResume: Bool {
        guard !completed, position.isFinite, position > 10 else { return false }
        guard duration > 0 else { return true }
        return position < duration - 20
    }

    /// 列表副标题：`12:34 / 45:00 · 28%`、`已看完 · 45:00`
    var subtitle: String {
        let total = duration > 0 ? PlaybackTimeText.text(duration) : "--:--"
        if completed { return "已看完 · \(total)" }
        let watched = PlaybackTimeText.text(position)
        if duration > 0 {
            return "\(watched) / \(total) · \(Int((progress * 100).rounded()))%"
        }
        return "已看 \(watched)"
    }
}

/// 历史和播放页共用的时间格式（与 LocalPlayerView 里的 `PlayerTime.text` 输出一致）
enum PlaybackTimeText {
    static func text(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - 播放历史存储

/// 本地播放历史（UserDefaults）。
///
/// 设计要点：
/// 1. 最多 `maxEntries`（50）条，只保留 `retentionDays`（30）天内的记录，每次写入自动清理；
/// 2. 兼容旧版断点键 `local.pos.<pickcode>`：写入时同步维护，读取续播点时与历史记录取较大值，
///    已看完则把旧断点删掉，保证历史记录不会让续播位置回退；
/// 3. 起播阶段（续播 seek 还没生效）传入的较小位置不会覆盖已存的较大位置（`allowRewind` 控制）；
/// 4. 只存 pickcode / 文件名 / 进度，不存直链、Cookie、UA 等任何敏感信息。
///
/// 所有方法都在主线程（`@MainActor`），SwiftUI 视图直接读 `PlaybackHistoryStore.shared.entries` 即可获得刷新。
@MainActor
@Observable
final class PlaybackHistoryStore {
    static let shared = PlaybackHistoryStore()

    /// 最多保留条数
    static let maxEntries = 50
    /// 保留天数
    static let retentionDays = 30
    /// UserDefaults 存储键前缀；完整键 = 前缀 + 账号隔离键（未登录为 `guest`）
    static let storageKeyPrefix = "playback.history.v1."
    /// 旧版断点键前缀（全局，不分账号；只参与续播，不用于展示历史）
    static let legacyPositionPrefix = "local.pos."
    /// 账号隔离键在 UserDefaults 里的键名，由 `AuthStore` 写入（UID 的 SHA-256 摘要，非明文）
    static let accountDefaultsKey = "auth.accountKey"
    /// 未登录 / 没有账号隔离键时使用的命名空间
    static let guestScope = "guest"
    /// 旧版断点已迁移的标记（诊断用；全局键本身在迁移时删除）
    static let legacyMigratedFlag = "playback.history.v1.legacyMigrated"

    /// 全部历史，按 `updatedAt` 倒序，已做 50 条 / 30 天裁剪
    private(set) var entries: [PlaybackHistoryEntry] = []
    /// 当前读取 / 写入的账号命名空间（空 = 未登录）
    private(set) var accountKey: String = ""

    /// 旧版断点的账号内副本（`local.pos.<pickcode>` 首次加载时迁移到这里，之后只读写这份）
    @ObservationIgnored private var legacyPositions: [String: Double] = [:]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadState()
    }

    /// 当前账号的完整存储键（诊断 / 清理用）
    var storageKey: String {
        Self.storageKey(for: accountKey)
    }

    static func storageKey(for accountKey: String) -> String {
        storageKeyPrefix + (accountKey.isEmpty ? guestScope : accountKey)
    }

    /// 旧版断点的账号内存储键
    static func legacyStorageKey(for accountKey: String) -> String {
        storageKey(for: accountKey) + ".legacy"
    }

    /// 重新读取账号与历史。账号切换 / 退出登录后由 AuthStore 调用，
    /// 也可以在任何视图出现时调用；不同账号的历史互不可见。
    func reload() {
        loadState()
    }

    /// 每次读写前同步账号，避免一个账号的操作落到另一个账号的命名空间
    private func syncAccountIfNeeded() {
        guard (defaults.string(forKey: Self.accountDefaultsKey) ?? "") != accountKey else { return }
        reload()
    }

    private func loadState() {
        let key = defaults.string(forKey: Self.accountDefaultsKey) ?? ""
        accountKey = key
        entries = Self.cleaned(Self.decoded(from: defaults, accountKey: key), now: Date())
        let legacy = Self.decodedLegacy(from: defaults, accountKey: key)
        if key.isEmpty {
            // 未登录不认领任何旧断点，等登录后由当时登录的账号接管
            legacyPositions = legacy
        } else {
            // 旧版全局断点 `local.pos.*` 无法归属具体账号：首次由登录后的账号接管并删除全局键，
            // 之后登录的其它账号既看不到也读不到这份断点。
            let migrated = Self.migrateGlobalLegacy(into: legacy, defaults: defaults)
            legacyPositions = migrated.map
            if migrated.changed {
                Self.persistLegacy(migrated.map, defaults: defaults, accountKey: key)
                defaults.set(true, forKey: Self.legacyMigratedFlag)
            }
        }
    }

    // MARK: 查询

    func entry(for pickcode: String) -> PlaybackHistoryEntry? {
        syncAccountIfNeeded()
        guard !pickcode.isEmpty else { return nil }
        return entries.first { $0.pickcode == pickcode }
    }

    /// 还能继续观看的历史（未看完且有有效位置），按时间倒序
    var resumableEntries: [PlaybackHistoryEntry] {
        entries.filter { $0.canResume }
    }

    /// 最近 `limit` 条历史（默认最多 50 条）
    func recent(_ limit: Int = PlaybackHistoryStore.maxEntries) -> [PlaybackHistoryEntry] {
        syncAccountIfNeeded()
        return Array(entries.prefix(max(0, limit)))
    }

    func progress(for pickcode: String) -> Double {
        entry(for: pickcode)?.progress ?? 0
    }

    /// 旧版断点（`local.pos.<pickcode>` 已迁移到当前账号）的续播位置，没有返回 0。
    /// 只读当前账号命名空间里的副本，不会读到其它账号的旧断点。
    func legacyPosition(for pickcode: String) -> Double {
        syncAccountIfNeeded()
        guard !pickcode.isEmpty, let value = legacyPositions[pickcode], value.isFinite, value > 0 else { return 0 }
        return value
    }

    /// 记录旧版断点的账号内副本（`nil` 表示删除）
    private func setLegacyPosition(_ value: Double?, for pickcode: String) {
        guard !pickcode.isEmpty else { return }
        let old = legacyPositions[pickcode]
        if let value {
            legacyPositions[pickcode] = value
        } else {
            legacyPositions.removeValue(forKey: pickcode)
        }
        if old != legacyPositions[pickcode] {
            Self.persistLegacy(legacyPositions, defaults: defaults, accountKey: accountKey)
        }
    }

    /// 续播位置（秒）：历史记录与旧版 `local.pos.<pickcode>` 取较大值，历史数据绝不会让续播点回退。
    /// 已看完、或续播点距离结尾 30 秒以内 → 返回 0（从头播放）。
    /// 播放页 `resumeIfNeeded()` 与未来云盘首页的「继续观看」都调用这个接口。
    func resumePosition(for pickcode: String) -> Double {
        syncAccountIfNeeded()
        guard !pickcode.isEmpty else { return 0 }
        let legacy = legacyPosition(for: pickcode)
        guard let item = entry(for: pickcode) else { return legacy }
        if item.completed { return 0 }
        let saved = item.position.isFinite ? max(0, item.position) : 0
        let position = max(saved, legacy)
        if item.duration > 0, position >= item.duration - 30 { return 0 }
        return position
    }

    // MARK: 写入

    /// 记录播放进度（退出 / 暂停 / 每 5 秒定时 / 拖动进度后调用）。
    ///
    /// - Parameter allowRewind: 用户主动往回拖过进度条或点过快退时为 `true`；
    ///   为 `false` 时如果新位置比已存位置更靠前（典型场景：续播 seek 还没生效就上报了 0），
    ///   会保留较大的旧位置，避免续播点被冲掉。
    func record(pickcode: String,
                fileName: String,
                position: Double,
                duration: Double,
                allowRewind: Bool = false,
                at date: Date = Date()) {
        syncAccountIfNeeded()
        guard !pickcode.isEmpty, position.isFinite else { return }
        let pos = max(0, position)
        let dur = duration.isFinite ? max(0, duration) : 0
        let legacy = legacyPosition(for: pickcode)

        var list = entries
        let finalPosition: Double
        if let index = list.firstIndex(where: { $0.pickcode == pickcode }) {
            var item = list[index]
            if !fileName.isEmpty { item.fileName = fileName }
            if dur > 0 { item.duration = dur }
            if allowRewind || item.completed || pos >= item.position {
                item.position = pos
            }
            item.completed = false
            item.updatedAt = date
            finalPosition = item.position
            list[index] = item
        } else {
            // 旧版断点比新位置更靠前时沿用旧断点，保证升级后第一次记录也不会让续播点回退
            let initial = allowRewind ? pos : max(pos, legacy)
            list.append(PlaybackHistoryEntry(pickcode: pickcode,
                                             fileName: fileName,
                                             position: initial,
                                             duration: dur,
                                             updatedAt: date,
                                             completed: false))
            finalPosition = initial
        }

        // 同步旧版断点（账号内副本），保持与旧版 local.pos.<pickcode> 相同的续播语义
        if allowRewind || finalPosition >= legacy {
            setLegacyPosition(finalPosition, for: pickcode)
        }

        commit(list, now: date)
    }

    /// 标记已看完（播放结束 / 播到结尾 30 秒内）：进度记为 100%，并清掉旧版断点，下次从头播。
    func markCompleted(pickcode: String,
                       fileName: String = "",
                       duration: Double = 0,
                       at date: Date = Date()) {
        syncAccountIfNeeded()
        guard !pickcode.isEmpty else { return }
        let dur = duration.isFinite ? max(0, duration) : 0

        var list = entries
        if let index = list.firstIndex(where: { $0.pickcode == pickcode }) {
            var item = list[index]
            if !fileName.isEmpty { item.fileName = fileName }
            if dur > 0 { item.duration = dur }
            item.position = item.duration
            item.completed = true
            item.updatedAt = date
            list[index] = item
        } else {
            list.append(PlaybackHistoryEntry(pickcode: pickcode,
                                             fileName: fileName,
                                             position: dur,
                                             duration: dur,
                                             updatedAt: date,
                                             completed: true))
        }

        setLegacyPosition(nil, for: pickcode)
        commit(list, now: date)
    }

    /// 删除一条历史（同时删掉旧版断点）
    func remove(pickcode: String) {
        syncAccountIfNeeded()
        guard !pickcode.isEmpty else { return }
        setLegacyPosition(nil, for: pickcode)
        commit(entries.filter { $0.pickcode != pickcode })
    }

    /// 清空当前账号的历史（同时清掉当前账号的旧版断点；其它账号的数据不受影响）
    func removeAll() {
        syncAccountIfNeeded()
        legacyPositions = [:]
        Self.persistLegacy([:], defaults: defaults, accountKey: accountKey)
        commit([])
    }

    /// 清理 30 天前的记录并按 50 条截断（每次写入会自动执行，也可手动调用）
    func prune(now: Date = Date()) {
        syncAccountIfNeeded()
        commit(entries, now: now)
    }

    // MARK: 私有

    private func commit(_ list: [PlaybackHistoryEntry], now: Date = Date()) {
        let cleaned = Self.cleaned(list, now: now)
        entries = cleaned
        if let data = try? JSONEncoder().encode(cleaned) {
            defaults.set(data, forKey: Self.storageKey(for: accountKey))
        }
    }

    private static func decoded(from defaults: UserDefaults, accountKey: String) -> [PlaybackHistoryEntry] {
        guard let data = defaults.data(forKey: storageKey(for: accountKey)),
              let list = try? JSONDecoder().decode([PlaybackHistoryEntry].self, from: data) else {
            return []
        }
        return list
    }

    private static func decodedLegacy(from defaults: UserDefaults, accountKey: String) -> [String: Double] {
        guard let data = defaults.data(forKey: legacyStorageKey(for: accountKey)),
              let map = try? JSONDecoder().decode([String: Double].self, from: data) else {
            return [:]
        }
        return map
    }

    private static func persistLegacy(_ map: [String: Double], defaults: UserDefaults, accountKey: String) {
        let key = legacyStorageKey(for: accountKey)
        if map.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: key)
        }
    }

    /// 把旧版全局断点 `local.pos.<pickcode>` 迁移进当前账号并删除全局键。
    /// 返回迁移后的映射以及是否有变化。
    private static func migrateGlobalLegacy(into existing: [String: Double],
                                            defaults: UserDefaults) -> (map: [String: Double], changed: Bool) {
        // 迁移完成后不再每次启动都扫描整个 UserDefaults plist（容器里路径 hook 使这一步更贵）
        guard !defaults.bool(forKey: legacyMigratedFlag) else { return (existing, false) }
        var map = existing
        var changed = false
        let prefix = legacyPositionPrefix
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let pickcode = String(key.dropFirst(prefix.count))
            let value = defaults.double(forKey: key)
            defaults.removeObject(forKey: key)
            changed = true
            guard !pickcode.isEmpty, value.isFinite, value > 0 else { continue }
            map[pickcode] = max(map[pickcode] ?? 0, value)
        }
        return (map, changed)
    }

    /// 去重、剔除超过 30 天的、按更新时间倒序、截断到 50 条
    private static func cleaned(_ list: [PlaybackHistoryEntry], now: Date) -> [PlaybackHistoryEntry] {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        var seen = Set<String>()
        var result: [PlaybackHistoryEntry] = []
        result.reserveCapacity(min(list.count, maxEntries))
        for item in list.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            guard item.updatedAt >= cutoff else { continue }
            guard !item.pickcode.isEmpty, seen.insert(item.pickcode).inserted else { continue }
            result.append(item)
            if result.count >= maxEntries { break }
        }
        return result
    }
}

// MARK: - 睡眠定时器

/// 播放器睡眠定时器：关闭 / 15 / 30 / 45 / 60 分钟。
///
/// 纯本地、内存状态（不写 UserDefaults，不携带敏感信息）。到点后：
/// 1. 先停掉计时 Task；2. `option` 归零；3. 调 `onFire?()`（播放页里注入为暂停播放并保存进度）；
/// 4. `fireCount` 自增，播放页也可以用 `.onChange(of: sleepTimer.fireCount)` 监听。
/// 播放器关闭 / 消失时必须调用 `cancel()`。
@MainActor
@Observable
final class SleepTimerController {
    enum Option: Int, CaseIterable, Identifiable, Equatable, Sendable {
        case off = 0
        case min15 = 15
        case min30 = 30
        case min45 = 45
        case min60 = 60

        var id: Int { rawValue }
        var minutes: Int { rawValue }
        var isOn: Bool { rawValue > 0 }
        var title: String { isOn ? "\(rawValue) 分钟" : "关闭" }
        var icon: String { isOn ? "moon.zzz" : "moon" }
    }

    /// 当前选项（关闭时为 `.off`）
    private(set) var option: Option = .off
    /// 到点时间（关闭时为 nil）
    private(set) var deadline: Date?
    /// 剩余秒数（每 0.5 秒刷新，供 UI 显示倒计时）
    private(set) var remaining: TimeInterval = 0
    /// 每次到点自增
    private(set) var fireCount = 0

    var isActive: Bool { option.isOn && deadline != nil }

    /// 到点回调：播放页注入「暂停播放并保存进度」
    @ObservationIgnored var onFire: (@MainActor () -> Void)?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    /// 剩余时间文案 `MM:SS`
    var remainingText: String {
        let total = Int(max(0, remaining).rounded(.up))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    /// 选中某个选项；对已经激活的同一选项再点一次 = 关闭
    func toggle(_ option: Option) {
        if self.option == option, isActive {
            cancel()
        } else {
            start(option)
        }
    }

    /// 启动定时；传 `.off` 等价于取消
    func start(_ option: Option) {
        cancel()
        guard option.isOn else { return }
        self.option = option
        let deadline = Date().addingTimeInterval(TimeInterval(option.minutes) * 60)
        self.deadline = deadline
        remaining = deadline.timeIntervalSinceNow
        ticker = Task { [weak self] in
            while true {
                guard let self, !Task.isCancelled else { return }
                let left = deadline.timeIntervalSinceNow
                if left <= 0 {
                    self.fire()
                    return
                }
                self.remaining = left
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    /// 取消定时并复位（播放器关闭 / 消失时调用）
    func cancel() {
        ticker?.cancel()
        ticker = nil
        deadline = nil
        remaining = 0
        option = .off
    }

    private func fire() {
        ticker?.cancel()
        ticker = nil
        deadline = nil
        remaining = 0
        option = .off
        // 先通知播放器暂停播放，再自增计数让 UI 刷新
        onFire?()
        fireCount += 1
    }
}

// MARK: - 给首页 / 播放列表用的 SwiftUI 历史列表（可选接入）

#if canImport(SwiftUI)

/// 播放历史列表：给云盘首页 / 设置页做「继续观看」入口用。
/// 只负责展示与回调，不解析直链：点击后由调用方用 `API115.downloadURL(pickcode:)` 解析出 URL，
/// 再构造 `PlayerTarget(entry:url:)`（见下方扩展）并弹出 `LocalPlayerView`。
struct PlaybackHistoryListView: View {
    var onSelect: (PlaybackHistoryEntry) -> Void

    @State private var confirmingClear = false

    private var store: PlaybackHistoryStore { .shared }

    var body: some View {
        List {
            if store.entries.isEmpty {
                ContentUnavailableView("还没有播放记录",
                                       systemImage: "clock.arrow.circlepath",
                                       description: Text("播放过的视频会出现在这里"))
            } else {
                Section {
                    ForEach(store.entries) { entry in
                        Button {
                            onSelect(entry)
                        } label: {
                            row(entry)
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                store.remove(pickcode: entry.pickcode)
                            } label: {
                                Label("删除记录", systemImage: "trash")
                            }
                        }
                    }
                } header: {
                    Text("最近播放")
                } footer: {
                    Text("最多保留 \(PlaybackHistoryStore.maxEntries) 条，30 天后自动清理。")
                }

                Section {
                    Button(role: .destructive) {
                        confirmingClear = true
                    } label: {
                        Label("清空播放历史", systemImage: "trash")
                    }
                }
            }
        }
        .navigationTitle("播放历史")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { store.reload() }
        .confirmationDialog("清空全部播放历史？",
                            isPresented: $confirmingClear,
                            titleVisibility: .visible) {
            Button("清空", role: .destructive) { store.removeAll() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("同时会清掉所有续播断点。")
        }
    }

    private func row(_ entry: PlaybackHistoryEntry) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 34, height: 34)
                Image(systemName: entry.completed ? "checkmark.circle.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(entry.completed ? Color.green : Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(entry.subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if !entry.completed, entry.duration > 0 {
                Text("\(Int((entry.progress * 100).rounded()))%")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
    }
}

extension PlayerTarget {
    /// 从播放历史构造播放目标（url 由调用方先解析直链再传入）。
    @MainActor
    init(entry: PlaybackHistoryEntry, url: URL) {
        self.init(title: entry.title, url: url, pickcode: entry.pickcode)
    }
}

#endif
