import Foundation

// 合成数据测试：不联网、不读凭据、不调用真实 115、不编译 SwiftUI。
// 编译：见 Tests/playlist_logic/run.sh（在 oracle 上用 swiftc 编译
// PlaybackPlaylist.swift + DirectoryCache.swift + 本文件；PlaybackPlaylist.swift 里的
// SwiftUI 控件被 `#if canImport(SwiftUI)` 包住，Linux 上不参与编译）。
//
// 覆盖：
//   1. PlaylistQueue：去重 / 跳过空 pickcode / 上一集下一集 / 队首队尾边界（不绕回）
//   2. PlaylistQueue(loadedItems:sortMode:)：只看已加载、只收视频、不受界面筛选影响、
//      顺序跟随 sortMode（原始 / 名称自然序 / 大小升 / 大小降）、搜索范围与分页边界
//   3. PlaybackPlaylistBridge：自动下一集默认关闭、开关持久化、手动切集请求、
//      notifyPlaybackEnded（真的播完信号）、切集失败保留当前播放、重新请求清失败提示
//   4. FakeBrowserDelegate：镜像 BrowserList.handlePlaylistRequest 的纯逻辑替身，
//      验证「重新解析直链 → 新 UUID target → 旧 target 被替换」「解析失败 target 不变」

// MARK: - DirectFile 替身（存储字段与 Sources/API115.swift 一致，isVideo 沿用同一套扩展名）

struct DirectFile: Identifiable, Equatable {
    let id: String
    let name: String
    let isDir: Bool
    let size: Int64
    let pickcode: String
    let icon: String

    var isVideo: Bool {
        guard !isDir else { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        return ["mp4", "mkv", "avi", "mov", "m4v", "ts", "m2ts", "webm", "flv", "wmv",
                "rmvb", "rm", "mpg", "mpeg", "3gp", "m3u8"].contains(ext)
    }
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

func equalOptional<T: Equatable>(_ actual: T?, _ expected: T?, _ message: String) {
    checks += 1
    if actual != expected {
        failures.append("\(message): 实际 \(String(describing: actual)) / 期望 \(String(describing: expected))")
    }
}

// MARK: - 合成数据构造

func folder(_ id: String, _ name: String) -> DirectFile {
    DirectFile(id: id, name: name, isDir: true, size: 0, pickcode: "", icon: "")
}

func video(_ id: String, _ name: String, size: Int64 = 100, pickcode: String? = nil) -> DirectFile {
    DirectFile(id: id, name: name, isDir: false, size: size,
               pickcode: pickcode ?? "pc-\(id)", icon: "ico")
}

func otherFile(_ id: String, _ name: String, size: Int64 = 10) -> DirectFile {
    DirectFile(id: id, name: name, isDir: false, size: size, pickcode: "pc-\(id)", icon: "ico")
}

func ep(_ pickcode: String, _ title: String = "") -> PlaylistEpisode {
    PlaylistEpisode(pickcode: pickcode, title: title)
}

func pickcodes(_ queue: PlaylistQueue) -> [String] {
    queue.episodes.map { $0.pickcode }
}

/// 镜像 BrowserView.FileFilter（BrowserView 依赖 SwiftUI，这里只用于验证筛选不影响队列）
enum FileFilterMirror {
    case all, video, folder
}

// MARK: - 1. PlaylistQueue 基本语义

do {
    // 空队列
    let empty = PlaylistQueue.empty
    equal(empty.count, 0, "空队列 count 为 0")
    check(empty.isEmpty, "空队列 isEmpty")
    equalOptional(empty.index(of: "a"), nil, "空队列找不到任何条目")
    equalOptional(empty.next(after: "a"), nil, "空队列没有下一集")
    equalOptional(empty.previous(before: "a"), nil, "空队列没有上一集")

    // 去重 + 跳过空 pickcode + 默认标题
    let raw = [ep("a", "第1集"), ep(""), PlaylistEpisode(pickcode: "b", title: ""),
               ep("a", "重复的 a"), PlaylistEpisode(pickcode: "  ", title: "空白 pickcode 也算非空？")]
    let queue = PlaylistQueue(episodes: raw)
    // 注意：pickcode 只跳过「空串」，纯空格视为调用方的数据问题，这里只验证空串被跳过
    equal(pickcodes(queue), ["a", "b", "  "], "重复 pickcode 只保留第一次出现，空 pickcode 被跳过")
    equal(queue.episodes[0].title, "第1集", "标题保留")
    equal(queue.episodes[1].title, "未知文件", "空标题回落为「未知文件」")
    equal(queue.count, 3, "去重后的数量")
    equal(ep("a", "").title, "未知文件", "PlaylistEpisode 空标题回落")
    equal(ep("a", "   ").title, "   ", "非空标题原样保留（不 trim）")

    // index
    equalOptional(queue.index(of: "a"), 0, "index(a) = 0")
    equalOptional(queue.index(of: "b"), 1, "index(b) = 1")
    equalOptional(queue.index(of: "不存在"), nil, "不存在的 pickcode 没有 index")
    equalOptional(queue.index(of: ""), nil, "空 pickcode 没有 index")
}

// MARK: - 2. 上一集 / 下一集 / 边界（不绕回）

do {
    let queue = PlaylistQueue(episodes: [ep("e1", "第1集"), ep("e2", "第2集"), ep("e3", "第3集")])

    // 队首
    equalOptional(queue.previous(before: "e1"), nil, "队首没有上一集（不绕回队尾）")
    equalOptional(queue.next(after: "e1")?.pickcode, "e2", "队首的下一集是第2集")
    equalOptional(queue.next(after: "e1")?.title, "第2集", "下一集带标题")

    // 中间
    equalOptional(queue.next(after: "e2")?.pickcode, "e3", "中间的下一集")
    equalOptional(queue.previous(before: "e2")?.pickcode, "e1", "中间的上一集")

    // 队尾
    equalOptional(queue.next(after: "e3"), nil, "队尾没有下一集（不绕回队首）")
    equalOptional(queue.previous(before: "e3")?.pickcode, "e2", "队尾的上一集")

    // 不在队列里的 pickcode
    equalOptional(queue.next(after: "zzz"), nil, "不在队列里的条目没有下一集")
    equalOptional(queue.previous(before: "zzz"), nil, "不在队列里的条目没有上一集")
    equalOptional(queue.next(after: ""), nil, "空 pickcode 没有下一集")

    // 单条目
    let single = PlaylistQueue(episodes: [ep("only", "单集")])
    equalOptional(single.next(after: "only"), nil, "单条目没有下一集")
    equalOptional(single.previous(before: "only"), nil, "单条目没有上一集")
    check(!single.isEmpty, "单条目不是空队列")
}

// MARK: - 3. 从已加载条目构造队列（真实入口）

let ep1 = video("1", "第1集.mp4", size: 300)
let ep2 = video("2", "第2集.mp4", size: 100)
let ep3 = video("3", "第10集.mp4", size: 200)
let ep4 = video("4", "第4集.mp4", size: 100)
let dirA = folder("d1", "合集")
let dirNamedMp4 = folder("d2", "看起来像视频.mp4")
let song = otherFile("a1", "片头曲.mp3")
let image = otherFile("i1", "封面.jpg")
let doc = otherFile("p1", "说明.pdf")

do {
    // 目录里的混合内容（115 原始顺序：文件夹 / 视频 / 音频 / 图片 / 文档交错）
    let loaded: [DirectFile] = [dirA, ep3, song, ep1, image, dirNamedMp4, ep2, doc, ep4]

    // 3.1 原始顺序：只收视频，保留原始相对顺序，文件夹（哪怕名字以 .mp4 结尾）不进队列
    let original = PlaylistQueue(loadedItems: loaded, sortMode: .original)
    equal(pickcodes(original), ["pc-3", "pc-1", "pc-2", "pc-4"], "original：只含视频且保持 115 原始顺序")
    equal(original.episodes.map { $0.title }, ["第10集.mp4", "第1集.mp4", "第2集.mp4", "第4集.mp4"],
          "队列条目带原始文件名")

    // 3.2 名称自然排序：按当前 sortMode 排序
    let byName = PlaylistQueue(loadedItems: loaded, sortMode: .name)
    equal(pickcodes(byName), ["pc-1", "pc-2", "pc-4", "pc-3"],
          "name：第1 → 第2 → 第4 → 第10（自然排序，不是字符串排序）")

    // 3.3 大小升序：100 的两个按名称自然排序（第2集、第4集）→ 200（第10集）→ 300（第1集）
    let bySizeAsc = PlaylistQueue(loadedItems: loaded, sortMode: .sizeAscending)
    equal(pickcodes(bySizeAsc), ["pc-2", "pc-4", "pc-3", "pc-1"], "sizeAscending：小数在前、同大小按名称自然排序")
    let bySizeDesc = PlaylistQueue(loadedItems: loaded, sortMode: .sizeDescending)
    equal(pickcodes(bySizeDesc), ["pc-1", "pc-3", "pc-2", "pc-4"], "sizeDescending：大数在前、同大小按名称自然排序")

    // 3.4 每个排序下都不含文件夹 / 音频 / 图片 / 文档
    for (label, queue) in [("original", original), ("name", byName),
                           ("sizeAscending", bySizeAsc), ("sizeDescending", bySizeDesc)] {
        equal(queue.count, 4, "\(label)：只有 4 个视频")
        check(!pickcodes(queue).contains(""), "\(label)：没有空 pickcode")
        check(queue.episodes.allSatisfy { $0.title.hasSuffix(".mp4") }, "\(label)：全部是视频条目")
        check(!queue.episodes.contains(where: { $0.title == "看起来像视频.mp4" }),
              "\(label)：文件夹不进队列")
    }

    // 3.5 next / previous 在新构造的队列上同样成立（首尾边界）
    equalOptional(byName.previous(before: "pc-1"), nil, "name 排序下队首是第1集，没有上一集")
    equalOptional(byName.next(after: "pc-1")?.pickcode, "pc-2", "name 排序下第1集的下一集是第2集")
    equalOptional(byName.next(after: "pc-3"), nil, "name 排序下队尾（第10集）没有下一集，不绕回")
}

// MARK: - 4. 不受界面筛选影响（只看文件夹 / 只看视频）

do {
    let loaded: [DirectFile] = [dirA, ep1, ep2, song, dirNamedMp4, ep3]

    // 镜像 BrowserList 的筛选：筛选只作用在界面显示上
    func visible(_ items: [DirectFile], filter: FileFilterMirror, sortMode: FileSortMode) -> [DirectFile] {
        let filtered: [DirectFile]
        switch filter {
        case .all: filtered = items
        case .video: filtered = items.filter { $0.isVideo }
        case .folder: filtered = items.filter { $0.isDir }
        }
        return FileSorter.sorted(filtered, by: sortMode)
    }

    // 「只看文件夹」时界面只剩文件夹；如果队列拿的是筛选结果就会是空队列 / 全是文件夹
    let folderOnly = visible(loaded, filter: .folder, sortMode: .original)
    check(folderOnly.allSatisfy { $0.isDir }, "「只看文件夹」时界面只显示文件夹")
    let queueFromLoaded = PlaylistQueue(loadedItems: loaded, sortMode: .original)
    equal(pickcodes(queueFromLoaded), ["pc-1", "pc-2", "pc-3"],
          "队列取自「已加载条目」而不是筛选结果：只看文件夹时仍有 3 集可切")
    // 对照：如果误用筛选结果，队列会变空（这正是修复前的行为）
    equal(PlaylistQueue(loadedItems: folderOnly, sortMode: .original).count, 0,
          "对照：拿筛选结果当队列（只看文件夹）会得到空队列 → 必须从已加载条目构造")
    equal(PlaylistQueue(loadedItems: visible(loaded, filter: .video, sortMode: .original), sortMode: .original).count,
          3, "对照：只看视频时筛选结果恰好一致（所以只有「只看文件夹」能暴露问题）")

    // 「只看文件夹」时点开队列里某一集也仍然能切集
    equalOptional(queueFromLoaded.next(after: "pc-1")?.pickcode, "pc-2",
                  "只看文件夹时队列内部依然连续")
    _ = visible(loaded, filter: .all, sortMode: .original)
}

// MARK: - 5. 搜索范围：不越过当前搜索结果

do {
    // 目录里有 5 个视频；搜索只返回其中 2 个（顺序为搜索结果顺序）
    let directory: [DirectFile] = [ep1, ep2, ep3, ep4, video("5", "第5集.mp4", size: 500)]
    let searchResults: [DirectFile] = [ep4, ep2]

    let dirQueue = PlaylistQueue(loadedItems: directory, sortMode: .original)
    let searchQueue = PlaylistQueue(loadedItems: searchResults, sortMode: .original)

    equal(dirQueue.count, 5, "目录队列含全部已加载视频")
    equal(pickcodes(searchQueue), ["pc-4", "pc-2"], "搜索时队列只含当前搜索结果，保持搜索结果顺序")
    equalOptional(searchQueue.next(after: "pc-4")?.pickcode, "pc-2", "搜索结果内可以到下一集")
    equalOptional(searchQueue.next(after: "pc-2"), nil,
                  "搜索结果最后一集没有下一集：不会越到目录里的第3集 / 第5集")
    equalOptional(searchQueue.previous(before: "pc-4"), nil, "搜索结果第一集没有上一集：不会越到目录里的第1集")
    check(searchQueue.next(after: "pc-2") == nil, "搜索队列到队尾即停")

    // 搜索排序同样只作用于当前搜索结果
    let searchByName = PlaylistQueue(loadedItems: searchResults, sortMode: .name)
    equal(pickcodes(searchByName), ["pc-2", "pc-4"], "搜索时按名称排序也只重排搜索结果")
    equal(searchByName.count, 2, "搜索时排序不会把未搜到的条目加进来")
}

// MARK: - 6. 分页边界：不越过已加载列表

do {
    // 第一页加载到 3 集，服务端还有 2 集（未加载）
    var loaded: [DirectFile] = [ep1, ep2, ep3]
    var queue = PlaylistQueue(loadedItems: loaded, sortMode: .original)
    equal(queue.count, 3, "第一页：队列只有已加载的 3 集")
    equalOptional(queue.next(after: "pc-3"), nil, "第一页最后一集没有下一集（不会去加载下一页）")
    equalOptional(queue.next(after: "pc-1")?.pickcode, "pc-2", "第一页内可以连续下一集")

    // 「加载更多」把第二页追加进已加载列表后，队列自然延长
    loaded.append(contentsOf: [ep4, video("5", "第5集.mp4", size: 500)])
    queue = PlaylistQueue(loadedItems: loaded, sortMode: .original)
    equal(queue.count, 5, "加载第二页后队列变成 5 集")
    equalOptional(queue.next(after: "pc-3")?.pickcode, "pc-4", "原来第一页队尾现在接上第二页第一集")
    equalOptional(queue.next(after: "pc-5"), nil, "第二页队尾依然不绕回")

    // 已加载列表变短（例如写操作后刷新）时，队列也随之收窄
    let shrunk = PlaylistQueue(loadedItems: [ep1], sortMode: .original)
    equal(shrunk.count, 1, "刷新后只剩 1 集")
    equalOptional(shrunk.next(after: "pc-1"), nil, "只剩 1 集时没有下一集")
}

// MARK: - 7. 缺 pickcode / 重复 pickcode 的目录条目

do {
    let noPick = video("x", "第6集.mp4", pickcode: "")
    let dupA = video("7", "第7集.mp4", pickcode: "pc-7")
    let dupB = video("8", "第7集-重复.mp4", pickcode: "pc-7")
    let loaded: [DirectFile] = [ep1, noPick, dupA, ep2, dupB]
    let queue = PlaylistQueue(loadedItems: loaded, sortMode: .original)
    equal(pickcodes(queue), ["pc-1", "pc-7", "pc-2"], "没有 pickcode 的视频不进队列，重复 pickcode 只留第一条")
    equal(queue.episodes[1].title, "第7集.mp4", "重复 pickcode 保留第一次出现的标题")
    equalOptional(queue.next(after: "pc-7")?.pickcode, "pc-2", "去重后仍能连续切集")

    // 整个目录一个视频都没有（例如只有文件夹 / 音频）
    let noVideos: [DirectFile] = [dirA, song, image, doc]
    let emptyQueue = PlaylistQueue(loadedItems: noVideos, sortMode: .name)
    check(emptyQueue.isEmpty, "没有视频时队列为空")
    equalOptional(emptyQueue.next(after: "pc-1"), nil, "空队列没有下一集")
}

// MARK: - 8. PlaybackPlaylistBridge / 自动下一集 / 切集失败（@MainActor）

func makeDefaults(_ tag: String) -> (defaults: UserDefaults, suite: String) {
    let suite = "playlist.logic.tests.\(tag).\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

func threeEpisodes() -> PlaylistQueue {
    PlaylistQueue(episodes: [ep("e1", "第1集.mp4"), ep("e2", "第2集.mp4"), ep("e3", "第3集.mp4")])
}

@MainActor
func runBridgeChecks() {
    // 8.1 自动下一集默认关闭（全新 UserDefaults，没有写入过任何值）
    do {
        let (defaults, suite) = makeDefaults("default-off")
        defer { defaults.removePersistentDomain(forName: suite) }
        equal(defaults.bool(forKey: PlaybackPreferenceKeys.autoNext), false, "偏好键未写入时 bool 为 false")
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        equal(bridge.autoAdvance, false, "自动下一集默认关闭")
        bridge.load(queue: threeEpisodes(), startingAt: "e1")
        equal(bridge.autoAdvance, false, "load 后依然是关闭（不会因为同步偏好而打开）")
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), false, "默认关闭时播完不发下一集请求")
        equalOptional(bridge.pendingRequest, nil, "默认关闭时没有切集请求")
        check(!bridge.isSwitching, "默认关闭时不是切换中")
    }

    // 8.2 用户可开关 + 持久化（与设置页 @AppStorage("player.autoNext") 共用 key）
    do {
        let (defaults, suite) = makeDefaults("toggle")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        equal(PlaybackPreferenceKeys.autoNext, "player.autoNext", "偏好键与设置页一致")
        bridge.setAutoAdvance(true)
        equal(bridge.autoAdvance, true, "打开后立即生效")
        equal(defaults.bool(forKey: "player.autoNext"), true, "开关写入 player.autoNext")
        // 新实例（重新进播放页 / 重启 App）读回同一开关
        let reopened = PlaybackPlaylistBridge(defaults: defaults)
        equal(reopened.autoAdvance, true, "新实例读回已打开的开关")
        bridge.setAutoAdvance(false)
        equal(defaults.bool(forKey: "player.autoNext"), false, "关闭写回 false")
        equal(PlaybackPlaylistBridge(defaults: defaults).autoAdvance, false, "新实例读回关闭状态")

        // 设置页（@AppStorage 直接写 UserDefaults）改了开关：refreshAutoAdvance / load 会同步
        defaults.set(true, forKey: PlaybackPreferenceKeys.autoNext)
        equal(bridge.autoAdvance, false, "外部写入后，未同步前内存值还没变")
        bridge.refreshAutoAdvance()
        equal(bridge.autoAdvance, true, "refreshAutoAdvance 同步外部改动")
        defaults.set(false, forKey: PlaybackPreferenceKeys.autoNext)
        bridge.load(queue: threeEpisodes(), startingAt: "e1")
        equal(bridge.autoAdvance, false, "load 时重新同步开关")

        // reset 不清开关
        bridge.setAutoAdvance(true)
        bridge.reset()
        equal(bridge.autoAdvance, true, "reset 清空队列但保留用户开关")
    }

    // 8.3 load / 位置文案 / 上一集下一集可用性
    do {
        let (defaults, suite) = makeDefaults("load")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        equal(bridge.isPlayingFromQueue, false, "未加载队列时不在队列里播放")
        equalOptional(bridge.positionText, nil, "未加载时没有位置文案")
        check(!bridge.canGoNext && !bridge.canGoPrevious, "未加载时两个方向都不可用")

        bridge.load(queue: threeEpisodes(), startingAt: "e1")
        equal(bridge.currentPickcode, "e1", "load 记录起始 pickcode")
        equal(bridge.currentPosition, 1, "第 1 集")
        equal(bridge.positionText, "第 1 / 3 集", "位置文案")
        equal(bridge.isPlayingFromQueue, true, "在队列里播放")
        check(!bridge.canGoPrevious, "队首不能上一集")
        check(bridge.canGoNext, "队首可以下一集")
        equalOptional(bridge.nextEpisode?.pickcode, "e2", "nextEpisode")
        equalOptional(bridge.previousEpisode, nil, "previousEpisode 为 nil")

        bridge.markPlaying(pickcode: "e2")
        equal(bridge.positionText, "第 2 / 3 集", "markPlaying 更新位置")
        check(bridge.canGoNext && bridge.canGoPrevious, "中间两个方向都可用")

        bridge.markPlaying(pickcode: "e3")
        equal(bridge.positionText, "第 3 / 3 集", "最后一集位置")
        check(!bridge.canGoNext, "队尾不能下一集")
        check(bridge.canGoPrevious, "队尾可以上一集")

        bridge.markPlaying(pickcode: "")
        equal(bridge.currentPickcode, "e3", "空 pickcode 不会覆盖当前条目")
    }

    // 8.4 startingAt 为 nil / 不在队列里 / 空队列（播放历史单条播放）
    do {
        let (defaults, suite) = makeDefaults("not-in-queue")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        bridge.setAutoAdvance(true)

        bridge.load(queue: threeEpisodes(), startingAt: nil)
        equalOptional(bridge.currentPickcode, nil, "startingAt nil 不记录当前条目")
        equal(bridge.isPlayingFromQueue, false, "不在队列里播放")
        check(!bridge.canGoNext && !bridge.canGoPrevious, "没有当前条目时两个方向都不可用")
        equalOptional(bridge.positionText, nil, "没有位置文案")
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), false, "没有当前条目时播完不发请求")

        bridge.load(queue: threeEpisodes(), startingAt: "zzz")
        equal(bridge.currentPickcode, "zzz", "队列外的 pickcode 只记录当前条目")
        equal(bridge.isPlayingFromQueue, false, "队列外条目不算从队列播放")
        check(!bridge.canGoNext && !bridge.canGoPrevious, "队列外条目两个方向都不可用")
        equal(bridge.notifyPlaybackEnded(pickcode: "zzz"), false, "队列外条目播完不发请求（超出已加载 / 搜索范围）")

        // 播放历史单条播放：队列为空
        bridge.load(queue: .empty, startingAt: "h1")
        equal(bridge.isPlayingFromQueue, false, "历史单条播放：空队列不在队列里")
        check(!bridge.canGoNext && !bridge.canGoPrevious, "历史单条播放没有上一集下一集")
        equal(bridge.notifyPlaybackEnded(pickcode: "h1"), false, "历史单条播放播完不切集")
        equal(bridge.autoAdvance, true, "历史单条播放不会改用户的自动下一集开关")
    }

    // 8.5 手动切集请求：上一集 / 下一集 / 去重 / 失败 / 重试
    do {
        let (defaults, suite) = makeDefaults("manual")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        bridge.load(queue: threeEpisodes(), startingAt: "e1")

        equal(bridge.requestPrevious(), false, "队首 requestPrevious 返回 false")
        equalOptional(bridge.pendingRequest, nil, "队首 requestPrevious 不产生请求")

        equal(bridge.requestNext(), true, "队首 requestNext 成功发出请求")
        equalOptional(bridge.pendingRequest?.episode.pickcode, "e2", "请求目标是下一集 e2")
        equalOptional(bridge.pendingRequest?.source, .manualNext, "请求来源是手动下一集")
        check(bridge.isSwitching, "有请求在等待处理时 isSwitching")
        equal(bridge.requestNext(), false, "已有请求在处理时不重复发请求")
        equal(bridge.requestPrevious(), false, "已有请求在处理时不插队")
        equal(bridge.currentPickcode, "e1", "请求还没处理完，当前条目不变")

        // 父视图处理完成：先 markPlaying 再 finish
        bridge.markPlaying(pickcode: "e2")
        bridge.finishPendingRequest()
        check(!bridge.isSwitching, "finishPendingRequest 后不再是切换中")
        equal(bridge.currentPickcode, "e2", "切集成功后当前条目是 e2")
        equal(bridge.positionText, "第 2 / 3 集", "位置更新为第 2 / 3 集")
        equalOptional(bridge.lastFailure, nil, "成功切集没有失败提示")

        equal(bridge.requestPrevious(), true, "中间 requestPrevious 成功")
        equalOptional(bridge.pendingRequest?.episode.pickcode, "e1", "上一集是 e1")
        equalOptional(bridge.pendingRequest?.source, .manualPrevious, "请求来源是手动上一集")
        bridge.failPendingRequest(message: "解析直链失败：网络错误")
        equalOptional(bridge.pendingRequest, nil, "失败后请求被清掉")
        equalOptional(bridge.lastFailure, "解析直链失败：网络错误", "失败原因记录在 lastFailure")
        equal(bridge.currentPickcode, "e2", "切集失败保留当前播放位置")
        equal(bridge.queue.count, 3, "切集失败不改队列")
        equal(bridge.positionText, "第 2 / 3 集", "切集失败位置文案不变")
        check(bridge.canGoNext && bridge.canGoPrevious, "切集失败后仍可重试 / 手动切集")

        // 重试：新请求会清掉上次失败提示
        equal(bridge.requestPrevious(), true, "失败后重试同一方向仍可发请求")
        equalOptional(bridge.lastFailure, nil, "新请求清掉上次失败提示")
        bridge.markPlaying(pickcode: "e1")
        bridge.finishPendingRequest()
        equal(bridge.positionText, "第 1 / 3 集", "重试成功后回到第 1 集")

        // 队尾
        bridge.markPlaying(pickcode: "e3")
        equal(bridge.requestNext(), false, "队尾 requestNext 返回 false（不绕回）")
        equalOptional(bridge.pendingRequest, nil, "队尾 requestNext 不产生请求")

        // clearFailure
        bridge.failPendingRequest(message: "x")
        equalOptional(bridge.lastFailure, "x", "失败提示已记录")
        bridge.clearFailure()
        equalOptional(bridge.lastFailure, nil, "clearFailure 清掉提示")
        equal(bridge.currentPickcode, "e3", "clearFailure 不影响当前条目")

        // load 清掉旧请求与旧失败
        bridge.failPendingRequest(message: "旧失败")
        bridge.requestPrevious()
        check(bridge.isSwitching, "有旧请求")
        bridge.load(queue: threeEpisodes(), startingAt: "e1")
        equalOptional(bridge.pendingRequest, nil, "load 清掉旧请求")
        equalOptional(bridge.lastFailure, nil, "load 清掉旧失败提示")

        // reset
        bridge.markPlaying(pickcode: "e2")
        bridge.requestNext()
        bridge.reset()
        equal(bridge.queue.count, 0, "reset 清空队列")
        equalOptional(bridge.currentPickcode, nil, "reset 清空当前条目")
        equalOptional(bridge.pendingRequest, nil, "reset 清掉请求")
        equalOptional(bridge.lastFailure, nil, "reset 清掉失败提示")
        check(!bridge.canGoNext && !bridge.canGoPrevious, "reset 后两个方向都不可用")
        equal(bridge.requestNext(), false, "reset 后不再发请求")
    }

    // 8.6 notifyPlaybackEnded：真的播完信号（自动下一集）
    do {
        let (defaults, suite) = makeDefaults("ended")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        bridge.setAutoAdvance(true)
        bridge.load(queue: threeEpisodes(), startingAt: "e1")

        // pickcode 对不上（例如旧播放器 / 其它条目的结束回调）：不发请求
        equal(bridge.notifyPlaybackEnded(pickcode: "e3"), false, "结束回调的 pickcode 与当前条目不符时不切集")
        equalOptional(bridge.pendingRequest, nil, "不匹配的结束回调不产生请求")

        // 正常：e1 播完 → 请求 e2，来源 autoNext
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), true, "开启自动下一集时 e1 播完发请求")
        equalOptional(bridge.pendingRequest?.episode.pickcode, "e2", "自动下一集目标是 e2")
        equalOptional(bridge.pendingRequest?.source, .autoNext, "请求来源是 autoNext")
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), false, "同一结束回调重复调用不会重复发请求")

        // 父视图切集成功
        bridge.markPlaying(pickcode: "e2")
        bridge.finishPendingRequest()
        equal(bridge.positionText, "第 2 / 3 集", "自动切到第 2 集")

        // e2 播完 → e3
        equal(bridge.notifyPlaybackEnded(pickcode: "e2"), true, "e2 播完自动请求 e3")
        equalOptional(bridge.pendingRequest?.episode.pickcode, "e3", "自动下一集目标是 e3")
        bridge.markPlaying(pickcode: "e3")
        bridge.finishPendingRequest()

        // e3（队尾）播完：没有下一集，不发请求、不绕回
        equal(bridge.notifyPlaybackEnded(pickcode: "e3"), false, "最后一集播完不发请求")
        equalOptional(bridge.pendingRequest, nil, "最后一集播完没有请求")
        equal(bridge.currentPickcode, "e3", "最后一集播完当前条目不变")
        equal(bridge.notifyPlaybackEnded(pickcode: "e3"), false, "最后一集再次调用仍不发请求")

        // 用户在播放中把自动下一集关掉：之后播完不再自动切
        bridge.load(queue: threeEpisodes(), startingAt: "e1")
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), true, "开关开启时 e1 播完会请求")
        bridge.finishPendingRequest()
        bridge.setAutoAdvance(false)
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), false, "关掉开关后播完不再自动切集")
        equalOptional(bridge.pendingRequest, nil, "关掉开关后没有请求")

        // 空 pickcode（旧调用方没传文件名时也不该崩）：按当前条目处理
        bridge.setAutoAdvance(true)
        equal(bridge.notifyPlaybackEnded(pickcode: ""), true, "空 pickcode 视为当前条目，正常发请求")
        equalOptional(bridge.pendingRequest?.episode.pickcode, "e2", "空 pickcode 的自动下一集目标仍是 e2")

        // 自动请求正在处理中，又收到播完回调：不重复发
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), false, "已有自动请求在处理时不会重复发")
    }

    // 8.7 自动下一集 + 失败：不推进当前条目，可重试
    do {
        let (defaults, suite) = makeDefaults("auto-fail")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        bridge.setAutoAdvance(true)
        bridge.load(queue: threeEpisodes(), startingAt: "e1")
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), true, "e1 播完发请求")
        bridge.failPendingRequest(message: "切换到「第2集.mp4」失败：直链解析超时")
        equal(bridge.currentPickcode, "e1", "自动切集失败保留当前条目")
        equalOptional(bridge.lastFailure, "切换到「第2集.mp4」失败：直链解析超时", "失败原因供播放页提示")
        equal(bridge.notifyPlaybackEnded(pickcode: "e1"), true, "失败后可以再次触发（重试）")
        equalOptional(bridge.lastFailure, nil, "重试请求清掉失败提示")
    }
}

// MARK: - 9. 镜像 BrowserList.handlePlaylistRequest 的纯逻辑替身

/// 解析失败原因（`Result.Failure` 必须遵循 `Error`）
struct ResolveError: Error, Equatable {
    let message: String
}

/// 播放目标（镜像 BrowserView.PlayerTarget：切集时换新 UUID 让播放页重建）
struct FakeTarget: Equatable {
    let id: UUID
    let pickcode: String
    let title: String
    let url: String
}

/// 镜像 BrowserList 里播放列表相关的逻辑（BrowserView 依赖 SwiftUI，Linux 上无法编译，这里用同构替身验证）：
/// - `open`：镜像 resolve()，先 load(queue:startingAt:) 再解析直链设置 target；
/// - `handlePending`：镜像 handlePlaylistRequest()，用 pickcode 重新解析直链，成功换新 UUID 的 target，
///   失败保留 target 不动；
/// - `endPlayback`：镜像 LocalPlayerView 在 session.ended 时调用 bridge.notifyPlaybackEnded(pickcode:)。
@MainActor
final class FakeBrowserDelegate {
    let bridge: PlaybackPlaylistBridge
    var target: FakeTarget?
    var resolving = false
    /// pickcode → 直链解析结果（模拟 API115.downloadURL 的成功 / 失败）
    var resolver: [String: Result<String, ResolveError>] = [:]
    /// 解析次数（每次切集都必须重新解析，不复用旧直链）
    private(set) var resolveCount: [String: Int] = [:]

    init(bridge: PlaybackPlaylistBridge) {
        self.bridge = bridge
    }

    func open(queue: PlaylistQueue, pickcode: String, title: String) {
        guard !resolving else { return }
        resolving = true
        bridge.load(queue: queue, startingAt: pickcode)
        switch resolve(pickcode) {
        case .success(let url):
            target = FakeTarget(id: UUID(), pickcode: pickcode, title: title, url: url)
        case .failure:
            bridge.reset()
        }
        resolving = false
    }

    /// 处理 bridge 的 pendingRequest（BrowserList 的 onChange(of: playlistBridge.pendingRequest)）
    func handlePending() {
        guard let request = bridge.pendingRequest else { return }
        guard !resolving else {
            bridge.failPendingRequest(message: "正在解析上一个播放地址，请稍候再试")
            return
        }
        guard bridge.queue.index(of: request.episode.pickcode) != nil else {
            bridge.finishPendingRequest()
            return
        }
        resolving = true
        switch resolve(request.episode.pickcode) {
        case .success(let url):
            bridge.markPlaying(pickcode: request.episode.pickcode)
            target = FakeTarget(id: UUID(),
                                pickcode: request.episode.pickcode,
                                title: request.episode.title,
                                url: url)
            bridge.finishPendingRequest()
        case .failure(let error):
            // 失败：target 不动，当前播放保留
            bridge.failPendingRequest(message: "切换到「\(request.episode.title)」失败：\(error.message)")
        }
        resolving = false
    }

    /// 播放页 session.ended → notifyPlaybackEnded → (若发出请求) 父视图处理
    @discardableResult
    func endPlayback(pickcode: String) -> Bool {
        let issued = bridge.notifyPlaybackEnded(pickcode: pickcode)
        if issued { handlePending() }
        return issued
    }

    private func resolve(_ pickcode: String) -> Result<String, ResolveError> {
        resolveCount[pickcode, default: 0] += 1
        return resolver[pickcode] ?? .failure(ResolveError(message: "没有配置这个 pickcode 的解析结果"))
    }
}

@MainActor
func runDelegateChecks() {
    // pickcode 用 v1 / v2 / v3，方便和 FakeBrowserDelegate.resolver 对应
    let loaded: [DirectFile] = [dirA, video("1", "第1集.mp4", size: 30, pickcode: "v1"), song,
                                video("2", "第2集.mp4", size: 20, pickcode: "v2"),
                                image, video("3", "第3集.mp4", size: 10, pickcode: "v3")]
    let queue = PlaylistQueue(loadedItems: loaded, sortMode: .original)

    // 9.1 手动下一集 / 上一集：每次都重新解析直链，target 换新 UUID
    do {
        let (defaults, suite) = makeDefaults("delegate-manual")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        let browser = FakeBrowserDelegate(bridge: bridge)
        browser.resolver = ["v1": .success("url-v1-a"), "v2": .success("url-v2-a"), "v3": .success("url-v3-a")]

        browser.open(queue: queue, pickcode: "v1", title: "第1集.mp4")
        guard let first = browser.target else { check(false, "open 后应有 target"); return }
        equal(first.pickcode, "v1", "点开的是 v1")
        equal(first.url, "url-v1-a", "open 解析到的直链")
        equal(browser.resolveCount["v1"], 1, "open 解析了 1 次 v1")
        equal(bridge.positionText, "第 1 / 3 集", "队列位置 1/3")
        check(!bridge.canGoPrevious && bridge.canGoNext, "队首：不能上一集，可以下一集")

        // 手动下一集
        check(bridge.requestNext(), "点「下一集」发出请求")
        browser.handlePending()
        guard let second = browser.target else { check(false, "切集后应有 target"); return }
        equal(second.pickcode, "v2", "切到 v2")
        equal(second.url, "url-v2-a", "v2 用本次新解析的直链")
        check(second.id != first.id, "target 换了新 UUID → 播放页连同旧播放器重建")
        equal(browser.resolveCount["v2"], 1, "v2 重新解析了 1 次")
        equal(browser.resolveCount["v1"], 1, "没有重复解析旧条目")
        equal(bridge.currentPickcode, "v2", "bridge 当前条目是 v2")
        check(!bridge.isSwitching, "请求已处理完")
        equalOptional(bridge.lastFailure, nil, "成功切集无失败提示")

        // 手动上一集：回到 v1，同样重新解析并换新 id
        check(bridge.requestPrevious(), "点「上一集」发出请求")
        browser.handlePending()
        guard let back = browser.target else { check(false, "返回后应有 target"); return }
        equal(back.pickcode, "v1", "回到 v1")
        check(back.id != second.id && back.id != first.id, "返回时也是新 UUID")
        equal(browser.resolveCount["v1"], 2, "v1 被重新解析（不复用第一次的直链）")
        equal(bridge.positionText, "第 1 / 3 集", "回到第 1 / 3 集")

        // 连续两次下一集到队尾，再点下一集不发请求
        browser.resolver["v1"] = .success("url-v1-b")   // 直链会过期，每次都从解析器取新值
        for expected in ["v2", "v3"] {
            check(bridge.requestNext(), "下一集发请求（目标 \(expected)）")
            browser.handlePending()
            equal(browser.target?.pickcode, expected, "切到 \(expected)")
        }
        equal(bridge.positionText, "第 3 / 3 集", "队尾位置 3/3")
        check(!bridge.canGoNext, "队尾不能再下一集")
        let last = browser.target
        equal(bridge.requestNext(), false, "队尾点下一集不发请求")
        equal(browser.target, last, "队尾点下一集不改 target")
    }

    // 9.2 切集失败：保留当前播放（target 不变），提示失败，队列与位置不变，可重试
    do {
        let (defaults, suite) = makeDefaults("delegate-fail")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        let browser = FakeBrowserDelegate(bridge: bridge)
        browser.resolver = ["v1": .success("url-v1"), "v2": .failure(ResolveError(message: "115 返回 500")), "v3": .success("url-v3")]

        browser.open(queue: queue, pickcode: "v1", title: "第1集.mp4")
        guard let playing = browser.target else { check(false, "open 后应有 target"); return }

        check(bridge.requestNext(), "请求下一集 v2")
        browser.handlePending()
        equal(browser.target, playing, "切集失败：target 完全不变（当前播放保留，不关闭播放页）")
        equal(browser.target?.pickcode, "v1", "仍在播放 v1")
        equal(browser.target?.url, "url-v1", "仍在播放 v1 原来的直链")
        equal(bridge.currentPickcode, "v1", "bridge 当前条目仍是 v1")
        equal(bridge.positionText, "第 1 / 3 集", "位置仍是 1/3")
        equal(bridge.queue.count, 3, "队列不变")
        check(!bridge.isSwitching, "失败后不再是切换中")
        equalOptional(bridge.lastFailure, "切换到「第2集.mp4」失败：115 返回 500", "失败原因交给播放页提示")
        check(bridge.canGoNext, "失败后仍可重试下一集")
        check(!browser.resolving, "解析状态已复位")
        equal(browser.resolveCount["v2"], 1, "失败的直链解析确实发生了一次")

        // 重试：这次解析成功
        browser.resolver["v2"] = .success("url-v2")
        check(bridge.requestNext(), "重试请求 v2")
        equalOptional(bridge.lastFailure, nil, "重试请求清掉失败提示")
        browser.handlePending()
        equal(browser.target?.pickcode, "v2", "重试成功切到 v2")
        check(browser.target?.id != playing.id, "成功切集换新 target id")
        equal(browser.target?.url, "url-v2", "用重试时解析到的新直链")
        equal(browser.resolveCount["v2"], 2, "v2 解析了 2 次")
    }

    // 9.3 自动下一集（默认关闭 → 用户打开 → 播完真的切集；失败保留；队尾停止）
    do {
        let (defaults, suite) = makeDefaults("delegate-auto")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        let browser = FakeBrowserDelegate(bridge: bridge)
        browser.resolver = ["v1": .success("url-v1"), "v2": .success("url-v2"), "v3": .success("url-v3")]

        browser.open(queue: queue, pickcode: "v1", title: "第1集.mp4")
        let first = browser.target

        // 默认关闭：播完不切
        equal(browser.endPlayback(pickcode: "v1"), false, "默认关闭时播完不切下一集")
        equal(browser.target, first, "默认关闭时播放目标不变")
        equal(bridge.positionText, "第 1 / 3 集", "默认关闭时仍停在 1/3")

        // 用户打开开关（播放页里的 toggle → bridge.setAutoAdvance）
        bridge.setAutoAdvance(true)
        equal(defaults.bool(forKey: PlaybackPreferenceKeys.autoNext), true, "开关写入 UserDefaults")

        // 播完 v1 → 自动切到 v2
        equal(browser.endPlayback(pickcode: "v1"), true, "打开开关后 v1 播完自动切下一集")
        equal(browser.target?.pickcode, "v2", "自动切到 v2")
        equal(browser.target?.url, "url-v2", "自动切集同样重新解析直链")
        check(browser.target?.id != first?.id, "自动切集也换新 target id")
        equal(bridge.positionText, "第 2 / 3 集", "自动切到第 2 / 3 集")

        // 播放历史提前标记 completed 不会造成切集：这里没有 endPlayback 调用时 target 不变
        // （历史 completed 的兼容触发已移除，只有 session.ended 的 notifyPlaybackEnded 会发请求）
        equal(bridge.pendingRequest == nil, true, "没有播完信号时不会凭空出现切集请求")
        equal(browser.target?.pickcode, "v2", "没有播完信号时 target 不变")

        // 用户的开关在自动切集后保持打开
        equal(bridge.autoAdvance, true, "自动切集后开关仍为打开")
        equal(PlaybackPlaylistBridge(defaults: defaults).autoAdvance, true, "重新进入播放页仍读到打开")

        // v2 播完但解析失败：保留 v2
        browser.resolver["v3"] = .failure(ResolveError(message: "超时"))
        let playingV2 = browser.target
        equal(browser.endPlayback(pickcode: "v2"), true, "v2 播完会尝试切到 v3")
        equal(browser.target, playingV2, "自动切集失败：仍停在 v2")
        equal(bridge.currentPickcode, "v2", "bridge 当前条目仍是 v2")
        equal(bridge.positionText, "第 2 / 3 集", "位置仍是 2/3")
        equalOptional(bridge.lastFailure, "切换到「第3集.mp4」失败：超时", "失败提示保留")

        // v3 重试成功，随后在队尾播完：不再切集、不绕回
        browser.resolver["v3"] = .success("url-v3")
        check(bridge.requestNext(), "失败后手动重试 v3")
        browser.handlePending()
        equal(browser.target?.pickcode, "v3", "切到 v3")
        equal(bridge.positionText, "第 3 / 3 集", "到第 3 / 3 集")
        let playingV3 = browser.target
        equal(browser.endPlayback(pickcode: "v3"), false, "队尾播完不发下一集请求")
        equal(browser.target, playingV3, "队尾播完 target 不变（不绕回第 1 集）")
        equal(bridge.positionText, "第 3 / 3 集", "队尾播完仍停在 3/3")

        // 用户关掉开关：再播完不切集
        bridge.setAutoAdvance(false)
        equal(defaults.bool(forKey: PlaybackPreferenceKeys.autoNext), false, "关闭写回 UserDefaults")
        browser.open(queue: queue, pickcode: "v1", title: "第1集.mp4")
        equal(browser.endPlayback(pickcode: "v1"), false, "关掉开关后播完不再自动切集")
        equal(browser.target?.pickcode, "v1", "关掉开关后停在 v1")
    }

    // 9.4 从播放历史单条播放：队列为空，播完不会误触自动下一集
    do {
        let (defaults, suite) = makeDefaults("delegate-history")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        bridge.setAutoAdvance(true)
        let browser = FakeBrowserDelegate(bridge: bridge)
        browser.resolver = ["h1": .success("url-h1")]
        // 镜像 playHistoryEntry → target 设置后 onChange(of: target?.pickcode) 走 load(queue: .empty, startingAt:)
        browser.open(queue: .empty, pickcode: "h1", title: "历史条目.mp4")
        equal(browser.target?.pickcode, "h1", "历史条目正常打开")
        equal(bridge.isPlayingFromQueue, false, "历史条目不在目录队列里 → 播放页不显示上一集/下一集控件")
        equal(browser.endPlayback(pickcode: "h1"), false, "历史单条播放播完不切集（即使开关是打开的）")
        equal(browser.target?.pickcode, "h1", "历史条目播完 target 不变")
        equal(bridge.autoAdvance, true, "历史单条播放不修改用户开关")
    }

    // 9.5 搜索时切集：队列只含搜索结果，不会切到搜索结果之外的视频；解析期间重复请求被拒
    do {
        let (defaults, suite) = makeDefaults("delegate-search")
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = PlaybackPlaylistBridge(defaults: defaults)
        let browser = FakeBrowserDelegate(bridge: bridge)
        browser.resolver = ["v2": .success("url-v2"), "v1": .success("url-v1"), "v3": .success("url-v3")]
        let searchResults = [video("2", "第2集.mp4", size: 20, pickcode: "v2"),
                             video("1", "第1集.mp4", size: 30, pickcode: "v1")]
        let searchQueue = PlaylistQueue(loadedItems: searchResults, sortMode: .original)

        browser.open(queue: searchQueue, pickcode: "v2", title: "第2集.mp4")
        equal(bridge.positionText, "第 1 / 2 集", "搜索队列位置 1/2")
        check(bridge.canGoNext, "搜索结果里还有下一集")
        check(bridge.requestNext(), "请求搜索结果里的下一集")
        equalOptional(bridge.pendingRequest?.episode.pickcode, "v1", "目标是搜索结果里的 v1")
        // 解析中父视图又收到请求（例如重复点击）：拒绝并保留当前播放
        browser.resolving = true
        browser.handlePending()
        equalOptional(bridge.pendingRequest, nil, "解析中被拒的请求会被清掉")
        check(bridge.lastFailure != nil, "解析中拒绝请求会记录提示原因")
        equal(browser.target?.pickcode, "v2", "被拒后仍停留在 v2")
        browser.resolving = false
        // 正常重试
        check(bridge.requestNext(), "解析结束后重试成功发出请求")
        browser.handlePending()
        equal(browser.target?.pickcode, "v1", "切到搜索结果里的 v1")
        equal(bridge.positionText, "第 2 / 2 集", "搜索队列最后一集")
        check(!bridge.canGoNext, "搜索队列队尾：不会越到目录里未搜到的视频")
        equal(bridge.requestNext(), false, "搜索队尾不发请求")
        equal(browser.target?.pickcode, "v1", "搜索队尾点击不改 target")
    }
}

MainActor.assumeIsolated {
    runBridgeChecks()
    runDelegateChecks()
}

// MARK: - 结果

print("playlist_logic: \(checks) checks, \(failures.count) failures")
if !failures.isEmpty {
    for failure in failures {
        print("FAIL: \(failure)")
    }
    exit(1)
}
print("OK")
