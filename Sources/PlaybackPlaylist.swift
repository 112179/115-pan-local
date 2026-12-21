import Foundation
import Observation
#if canImport(SwiftUI)
import SwiftUI
#endif

// MARK: - 播放列表模型

/// 播放列表里的一集。
///
/// 只保存 `pickcode` 与标题：**不保存任何直链**。每次切集都由负责展示的视图
/// 调用 `API115.downloadURL(pickcode:)` 重新解析，避免复用已过期的地址。
struct PlaylistEpisode: Identifiable, Hashable, Sendable {
    let pickcode: String
    let title: String

    var id: String { pickcode }

    init(pickcode: String, title: String) {
        self.pickcode = pickcode
        self.title = title.isEmpty ? "未知文件" : title
    }
}

/// 由「当前已加载的视频」构成的播放队列。
///
/// 约定：
/// 1. 顺序 = 调用方传入的顺序；目录页用 `init(loadedItems:sortMode:)`，顺序就是当前排序（默认 115 原始顺序），
///    且不受「只看文件夹 / 只看视频」筛选影响；
/// 2. 只包含已经加载到本地的条目，**不包含未加载的下一页**，因此自动连播永远不会越过已加载列表；
/// 3. 搜索时调用方只传入当前搜索结果，所以也不会越过当前搜索范围；
/// 4. 到队尾 / 队首返回 `nil`，不循环绕回。
struct PlaylistQueue: Equatable, Sendable {
    let episodes: [PlaylistEpisode]

    static let empty = PlaylistQueue(episodes: [])

    init(episodes: [PlaylistEpisode]) {
        var seen = Set<String>()
        var result: [PlaylistEpisode] = []
        result.reserveCapacity(episodes.count)
        for episode in episodes {
            guard !episode.pickcode.isEmpty else { continue }
            guard seen.insert(episode.pickcode).inserted else { continue }
            result.append(episode)
        }
        self.episodes = result
    }

    /// 从目录条目构造：只取视频（`DirectFile.isVideo`），顺序与传入数组一致，跳过没有 pickcode 的条目。
    init(items: [DirectFile]) {
        self.init(episodes: items.filter { $0.isVideo && !$0.isDir }.map {
            PlaylistEpisode(pickcode: $0.pickcode, title: $0.name)
        })
    }

    /// 从「当前已加载的条目」构造播放队列（目录页 `BrowserList` 用这个）。
    ///
    /// 规则（与界面筛选完全无关）：
    /// 1. **不受「只看文件夹 / 只看视频」筛选影响**：调用方传入整个已加载列表，筛选只改变界面显示；
    /// 2. 只取视频（`isVideo` 且不是文件夹），文件夹 / 音频 / 图片 / 文档都不进队列；
    /// 3. 顺序 = 按当前 `sortMode` 排序后的顺序（`.original` 即 115 返回的原始顺序）；
    ///    `FileSorter` 的排序只作用于传入的已加载条目，不会请求下一页；
    /// 4. 搜索时调用方只传当前搜索结果，所以队列不会超出当前搜索范围；
    /// 5. 没有 pickcode 的条目会被跳过，重复 pickcode 只保留第一次出现。
    init(loadedItems: [DirectFile], sortMode: FileSortMode) {
        let sorted = FileSorter.sorted(loadedItems, by: sortMode)
        self.init(items: sorted)
    }

    var isEmpty: Bool { episodes.isEmpty }
    var count: Int { episodes.count }

    func index(of pickcode: String) -> Int? {
        guard !pickcode.isEmpty else { return nil }
        return episodes.firstIndex { $0.pickcode == pickcode }
    }

    /// 下一集；已在队尾返回 nil（不绕回队首，也不会去加载下一页）
    func next(after pickcode: String) -> PlaylistEpisode? {
        guard let index = index(of: pickcode), index + 1 < episodes.count else { return nil }
        return episodes[index + 1]
    }

    /// 上一集；已在队首返回 nil
    func previous(before pickcode: String) -> PlaylistEpisode? {
        guard let index = index(of: pickcode), index > 0 else { return nil }
        return episodes[index - 1]
    }
}

// MARK: - 本地开关

/// 播放列表相关的本地偏好键（设置页与播放器共用同一 key）。
enum PlaybackPreferenceKeys {
    /// 播完自动下一集。**默认关闭**（未写入时 `bool(forKey:) == false`），避免未经选择连续播放。
    static let autoNext = "player.autoNext"
}

// MARK: - 切集请求

/// 切集请求：由 `PlaybackPlaylistBridge` 发出，父视图（持有 `fullScreenCover` 的视图）监听后
/// 重新解析直链并替换 `PlayerTarget`。
struct PlaylistSwitchRequest: Identifiable, Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case manualNext
        case manualPrevious
        case autoNext
    }

    let id: UUID
    let episode: PlaylistEpisode
    let source: Source

    init(episode: PlaylistEpisode, source: Source) {
        self.id = UUID()
        self.episode = episode
        self.source = source
    }
}

// MARK: - 播放列表桥接

/// 播放列表状态 + 上一集/下一集/自动下一集的桥接对象。
///
/// 用法（父视图，例如 `BrowserList`）：
/// 1. 播放前 `load(queue:startingAt:)` 把「当前已加载的视频」交给它；
/// 2. 播放页打开后用 `.environment(bridge)` 注入，`onChange(of: bridge.pendingRequest)` 处理切集：
///    重新 `API115.downloadURL(pickcode:)` → 替换 `PlayerTarget`（新 UUID）→ `markPlaying(pickcode:)` → `finishPendingRequest()`；
/// 3. 切集失败调用 `failPendingRequest(message:)`，请求被清掉、当前播放不受影响。
///
/// 播放页（`LocalPlayerView`）侧的接入点（已接线）：
/// - `@Environment(PlaybackPlaylistBridge.self) private var playlist: PlaybackPlaylistBridge?`
/// - 真的播完（`session.ended` 变为 true）时调用 `playlist?.notifyPlaybackEnded(pickcode: pickcode)`；
///   不靠播放历史里的 `completed` 猜测（历史在结束前 30 秒就会被标记看完，会提前切集）；
/// - 控制层放 `PlaylistTransportControls(bridge: playlist)` 即可获得上一集 / 下一集 / 自动下一集开关。
@MainActor
@Observable
final class PlaybackPlaylistBridge {
    /// 当前队列（空 = 不是从目录进入的播放，例如「继续观看」单条播放）
    private(set) var queue: PlaylistQueue = .empty
    /// 当前播放（或正在解析）的 pickcode
    private(set) var currentPickcode: String?
    /// 播完自动下一集（默认关闭；与设置页共用 `PlaybackPreferenceKeys.autoNext`）
    private(set) var autoAdvance: Bool = false
    /// 等待父视图处理的切集请求
    private(set) var pendingRequest: PlaylistSwitchRequest?
    /// 最近一次切集失败的原因（切换失败不会中断当前播放）
    private(set) var lastFailure: String?

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.autoAdvance = defaults.bool(forKey: PlaybackPreferenceKeys.autoNext)
    }

    // MARK: 查询

    var nextEpisode: PlaylistEpisode? {
        guard let currentPickcode else { return nil }
        return queue.next(after: currentPickcode)
    }

    var previousEpisode: PlaylistEpisode? {
        guard let currentPickcode else { return nil }
        return queue.previous(before: currentPickcode)
    }

    var canGoNext: Bool { nextEpisode != nil }
    var canGoPrevious: Bool { previousEpisode != nil }

    /// 当前条目在队列中的位置（1 起）；不在队列里返回 nil
    var currentPosition: Int? {
        guard let currentPickcode, let index = queue.index(of: currentPickcode) else { return nil }
        return index + 1
    }

    /// `第 2 / 10 集`；不在队列里返回 nil
    var positionText: String? {
        guard let position = currentPosition, queue.count > 0 else { return nil }
        return "第 \(position) / \(queue.count) 集"
    }

    /// 是否正在从目录队列里播放
    var isPlayingFromQueue: Bool { currentPosition != nil }

    /// 是否有请求正在等待父视图处理（解析中）
    var isSwitching: Bool { pendingRequest != nil }

    // MARK: 队列生命周期

    /// 播放前加载队列。`startingAt: nil` 或队列里没有该 pickcode 时只记录当前条目，
    /// 此时 `canGoNext / canGoPrevious` 都为 false。
    func load(queue: PlaylistQueue, startingAt pickcode: String?) {
        // 设置页可能刚改过「自动下一集」开关：每次进入播放前重新同步
        refreshAutoAdvance()
        self.queue = queue
        self.pendingRequest = nil
        self.lastFailure = nil
        if let pickcode, !pickcode.isEmpty {
            self.currentPickcode = pickcode
        } else {
            self.currentPickcode = nil
        }
    }

    /// 播放页确实打开后登记当前 pickcode（切集成功时由父视图调用）
    func markPlaying(pickcode: String) {
        guard !pickcode.isEmpty else { return }
        currentPickcode = pickcode
    }

    /// 清空队列与状态（播放页关闭 / 换账号）
    func reset() {
        queue = .empty
        currentPickcode = nil
        pendingRequest = nil
        lastFailure = nil
    }

    // MARK: 切集

    /// 请求下一集；没有下一集或已有请求在处理时返回 false
    @discardableResult
    func requestNext() -> Bool {
        request(episode: nextEpisode, source: .manualNext)
    }

    /// 请求上一集；没有上一集或已有请求在处理时返回 false
    @discardableResult
    func requestPrevious() -> Bool {
        request(episode: previousEpisode, source: .manualPrevious)
    }

    /// 播放页在播放结束时调用：只有开关开启且队列里有下一集才会发出切集请求。
    /// 返回是否真的发出了请求。
    @discardableResult
    func notifyPlaybackEnded(pickcode: String) -> Bool {
        guard autoAdvance else { return false }
        guard pickcode.isEmpty || pickcode == currentPickcode else { return false }
        return request(episode: nextEpisode, source: .autoNext)
    }

    /// 父视图处理完请求（成功或放弃）后调用
    func finishPendingRequest() {
        pendingRequest = nil
    }

    /// 切集失败：清掉请求并记录原因，队列与当前播放保持不变
    func failPendingRequest(message: String) {
        pendingRequest = nil
        lastFailure = message
    }

    /// 清除失败提示
    func clearFailure() {
        lastFailure = nil
    }

    // MARK: 自动下一集开关

    func setAutoAdvance(_ enabled: Bool) {
        autoAdvance = enabled
        defaults.set(enabled, forKey: PlaybackPreferenceKeys.autoNext)
    }

    /// 从 UserDefaults 重新同步开关（设置页改动后调用；未写入时为 false）
    func refreshAutoAdvance() {
        let value = defaults.bool(forKey: PlaybackPreferenceKeys.autoNext)
        if autoAdvance != value { autoAdvance = value }
    }

    // MARK: 私有

    private func request(episode: PlaylistEpisode?, source: PlaylistSwitchRequest.Source) -> Bool {
        guard let episode else { return false }
        guard pendingRequest == nil else { return false }
        // 队列固定：目标条目必须仍在当前队列里（不在队列里说明已超出当前已加载列表 / 搜索范围）
        guard queue.index(of: episode.pickcode) != nil else { return false }
        lastFailure = nil
        pendingRequest = PlaylistSwitchRequest(episode: episode, source: source)
        return true
    }
}

// MARK: - 播放器内的播放列表控件（已由 LocalPlayerView 接入）

#if canImport(SwiftUI)

/// 「上一集 / 下一集 / 自动下一集」控件，放在播放页控制层里（`LocalPlayerView.controls`）。
///
/// - 只在「从目录队列播放」时出现（`bridge.isPlayingFromQueue`），播放历史单条播放不会显示；
/// - 上一集 / 下一集只发出 `PlaylistSwitchRequest`，真正的重新解析直链与替换播放目标由 `BrowserList` 负责；
/// - 「自动下一集」开关默认关闭，直接读写 `PlaybackPreferenceKeys.autoNext`（与设置页共用同一 key）；
/// - `onInteraction` 在用户点按钮 / 拨开关时回调，播放页用它重置自动隐藏计时器，避免操作中途控制层消失。
struct PlaylistTransportControls: View {
    var bridge: PlaybackPlaylistBridge
    var onInteraction: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 22) {
                Button {
                    onInteraction?()
                    bridge.requestPrevious()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 16, weight: .semibold))
                }
                .disabled(!bridge.canGoPrevious || bridge.isSwitching)
                .opacity(bridge.canGoPrevious ? 1 : 0.35)
                .accessibilityLabel("上一集")

                if bridge.isSwitching {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else if let text = bridge.positionText {
                    Text(text)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                }

                Button {
                    onInteraction?()
                    bridge.requestNext()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 16, weight: .semibold))
                }
                .disabled(!bridge.canGoNext || bridge.isSwitching)
                .opacity(bridge.canGoNext ? 1 : 0.35)
                .accessibilityLabel("下一集")
            }
            .foregroundStyle(.white)

            if bridge.isPlayingFromQueue {
                Toggle(isOn: Binding(get: { bridge.autoAdvance },
                                     set: { value in
                                         onInteraction?()
                                         bridge.setAutoAdvance(value)
                                     })) {
                    Text("自动下一集")
                        .font(.caption2)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .foregroundStyle(.white.opacity(0.9))
                .accessibilityLabel("播完自动下一集")
            }

            if let failure = bridge.lastFailure {
                Text(failure)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
        }
    }
}

#endif
