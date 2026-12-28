import SwiftUI
import UIKit

struct DirRoute: Hashable {
    let id: String
    let name: String
}

struct PlayerTarget: Identifiable {
    let id = UUID()
    let title: String
    let url: URL
    let pickcode: String
}

/// 文件类型（按扩展名归类）：用于决定点击行为与图标，不改动 115 协议与解析逻辑。
enum FileKind: String {
    case folder, video, audio, image, pdf, archive, other

    var label: String {
        switch self {
        case .folder: return "文件夹"
        case .video: return "视频"
        case .audio: return "音频"
        case .image: return "图片"
        case .pdf: return "PDF"
        case .archive: return "压缩包"
        case .other: return "文件"
        }
    }

    var symbolName: String {
        switch self {
        case .folder: return "folder.fill"
        case .video: return "play.rectangle.fill"
        case .audio: return "music.note"
        case .image: return "photo"
        case .pdf: return "doc.text"
        case .archive: return "archivebox.fill"
        case .other: return "doc.fill"
        }
    }
}

enum FileSizeText {
    private static let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]

    /// 轻量纯算术文件大小格式化（十进制 1000 进制，对齐 ByteCountFormatter .file 风格，避免每行创建 formatter 实例）。
    static func format(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        if bytes < 1000 { return "\(bytes) B" }
        var value = Double(bytes)
        var unitIndex = 0
        while value >= 1000 && unitIndex < units.count - 1 {
            value /= 1000
            unitIndex += 1
        }
        switch unitIndex {
        case 1:
            return value < 10 ? String(format: "%.1f KB", value) : String(format: "%.0f KB", value)
        case 2:
            return String(format: "%.1f MB", value)
        default:
            return String(format: "%.2f %@", value, units[unitIndex])
        }
    }
}

extension DirectFile {
    // 只新增计算属性：DirectFile 的存储字段、Decodable 合成初始化器和 parseFiles 的字段映射
    //（fid/n/pc/sha/s/ico…）都保持原样，已有解析结果完全兼容。
    private static let audioExtensions: Set<String> = [
        "mp3", "flac", "m4a", "aac", "ape", "wav", "wave", "ogg", "oga", "opus", "wma", "alac",
        "aiff", "aif", "aifc", "mka", "mp2", "mpc", "wv", "dsf", "dff", "amr", "m4b", "caf", "mid", "midi",
    ]
    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "jfif", "png", "gif", "bmp", "webp", "heic", "heif", "tif", "tiff",
        "svg", "avif", "ico", "raw", "dng", "cr2", "nef", "arw", "psd",
    ]
    private static let archiveExtensions: Set<String> = [
        "zip", "rar", "7z", "zipx", "tar", "gz", "bz2", "xz", "tgz", "tbz", "tbz2", "txz",
        "zst", "lz", "lz4", "lzma", "cab", "iso", "dmg", "jar", "war", "apk", "ipa", "deb",
        "rpm", "arj", "ace", "sit", "sitx", "hqx",
    ]

    /// 小写扩展名（不含点），无扩展名时为空串
    var fileExtension: String {
        DirectFile.lowercaseExtension(of: name)
    }

    var isAudio: Bool {
        !isDir && Self.audioExtensions.contains(fileExtension)
    }

    var isImage: Bool {
        !isDir && Self.imageExtensions.contains(fileExtension)
    }

    var isPDF: Bool {
        !isDir && fileExtension == "pdf"
    }

    var isArchive: Bool {
        !isDir && Self.archiveExtensions.contains(fileExtension)
    }

    /// 能在 App 内播放器（LocalPlayerView）直接打开的媒体：视频或音频
    var isPlayable: Bool {
        !isDir && (isVideo || isAudio)
    }

    var kind: FileKind {
        if isDir { return .folder }
        if isVideo { return .video }
        if isAudio { return .audio }
        if isImage { return .image }
        if isPDF { return .pdf }
        if isArchive { return .archive }
        return .other
    }
}

enum FileFilter: String, CaseIterable {
    case all, video, folder

    var label: String {
        switch self {
        case .all: return "全部"
        case .video: return "只看视频"
        case .folder: return "只看文件夹"
        }
    }
}

private enum PendingFileAction {
    case rename, move, delete
}

struct BrowserList: View {
    @EnvironmentObject private var auth: AuthStore

    let cid: String
    let name: String

    // 目录列表状态：缓存 + 服务端分页游标 + generation 竞态防护
    @State private var listing = DirectoryListingState()
    /// 正在进行的「重置加载」对应的 generation（nil 表示没有）
    @State private var loadingGeneration: Int?
    /// 正在进行的加载更多
    @State private var loadingMore = false
    @State private var error: String?
    @State private var sortMode: FileSortMode = .original
    @State private var resolving = false
    @State private var resolvingName = ""
    @State private var target: PlayerTarget?

    // 播放列表：当前已加载视频的队列（上一集 / 下一集 / 自动下一集），只存 pickcode，不存直链
    @State private var playlistBridge = PlaybackPlaylistBridge()

    // 首页「继续观看」与播放历史（仅本地）
    @State private var showHistory = false
    @State private var pendingHistoryEntry: PlaybackHistoryEntry?
    @State private var playbackError: String?
    @State private var playbackErrorTitle = "无法播放"

    // 非媒体文件的动作面板：点击行后弹出，文件管理动作在面板关闭后交给既有的 alert / sheet 流程
    @State private var actionTarget: DirectFile?
    @State private var pendingAction: PendingFileAction?
    @State private var pendingItem: DirectFile?

    @State private var filter: FileFilter = .all
    @State private var query = ""
    // 搜索结果与目录列表共用同一套分页/竞态规则，但结果不进内存缓存
    @State private var searchListing = DirectoryListingState()
    @State private var searchActive = false
    @State private var searchScope = 0          // 0 当前目录 / 1 全盘
    @State private var searchLoadingGeneration: Int?
    @State private var searchingMore = false

    @State private var renameTarget: DirectFile?
    @State private var renameText = ""
    @State private var deleteTarget: DirectFile?
    @State private var showNewFolder = false
    @State private var newFolderName = ""

    // 多选批量操作
    @State private var selectionMode = false
    @State private var selectedItems: [String: DirectFile] = [:]
    @State private var batchDeleteConfirm = false
    @State private var destinationRequest: DestinationRequest?
    @ObservedObject private var driveFavorites = DriveFavoritesStore.shared

    private enum DestinationKind: String {
        case move, copy
    }

    private struct DestinationRequest: Identifiable {
        let id = UUID()
        let kind: DestinationKind
        let items: [DirectFile]
    }

    /// 容器里单页收敛到 150，降低首次 JSON 解析 + SwiftUI 行 diff 的主线程尖峰（仍可「加载更多」）
    private let pageSize = RuntimeEnvironment.isContainer ? 150 : 500

    var body: some View {
        presentationChain
    }

    // MARK: - body 拆分（降低单表达式的类型检查负担）

    // 说明：macOS 的 Xcode 26.3 报 “compiler unable to type-check expression in reasonable time”，
    // 原因是 body 单个表达式里同时堆叠了 List + 条件 Section（每个带 header/footer）+ 三个
    // toolbar item + searchable/searchScopes + 多个 onChange + background/overlay +
    // 六个 presentation 修饰符（fullScreenCover / sheet / alert / confirmationDialog）。
    // 下面把同一批修饰符按顺序拆进若干小的计算属性 / 子视图：结构、修饰符顺序、
    // 状态读写与闭包内容均保持原样，只是把一个大表达式切成多个小表达式。

    // 播放历史 / 失败提示宿主、全屏播放页、动作面板、重命名、新建文件夹、删除、移动文件夹
    private var presentationChain: some View {
        deletePresentedList
            .sheet(isPresented: destinationPresented) {
                FolderPicker { destination, _ in
                    commitDestination(to: destination)
                }
                .environmentObject(auth)
            }
    }

    // MARK: 列表内容

    private var listContent: some View {
        List {
            errorSection
            driveFavoritesSlot
            continueWatchingSlot
            loadingSection
            itemsSection
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private var errorSection: some View {
        if let error {
            Section {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder
    private var continueWatchingSlot: some View {
        if showsContinueWatching {
            continueWatchingSection
        }
    }

    @ViewBuilder
    private var driveFavoritesSlot: some View {
        if showsDriveFavorites { driveFavoritesSection }
    }

    private var showsDriveFavorites: Bool {
        cid == "0" && !searchActive && !selectionMode && !driveFavorites.items.isEmpty
    }

    private var driveFavoritesSection: some View {
        Section {
            ForEach(driveFavorites.items) { favorite in
                favoriteRow(favorite)
            }
        } header: {
            Text("收藏")
        } footer: {
            Text("长按可取消收藏。")
        }
    }

    @ViewBuilder
    private func favoriteRow(_ favorite: DriveFavorite) -> some View {
        if favorite.isDir {
            NavigationLink(value: DirRoute(id: favorite.id, name: favorite.name)) {
                FolderRow(name: favorite.name)
            }
            .contextMenu {
                Button(role: .destructive) {
                    driveFavorites.remove(ids: [favorite.id])
                } label: {
                    Label("取消收藏", systemImage: "star.slash")
                }
            }
        } else {
            let item = favorite.directFile
            Button {
                handleTap(item)
            } label: {
                FileRow(item: item)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(role: .destructive) {
                    driveFavorites.remove(ids: [favorite.id])
                } label: {
                    Label("取消收藏", systemImage: "star.slash")
                }
            }
        }
    }

    @ViewBuilder
    private var loadingSection: some View {
        if isLoading && listing.items.isEmpty && !searchActive {
            Section {
                HStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .padding(.vertical, 24)
            }
        }
    }

    @ViewBuilder
    private var itemsSection: some View {
        if searchActive {
            searchResultSection
        } else {
            directorySection
        }
    }

    // MARK: 搜索结果 Section

    private var searchResultSection: some View {
        let items = visibleItems
        return Section {
            searchResultRows(items)
        } header: {
            Text(DirectoryListNotice.searchHeader(mode: sortMode,
                                                  shown: items.count,
                                                  total: searchListing.total))
        } footer: {
            searchResultFooter(items)
        }
    }

    @ViewBuilder
    private func searchResultRows(_ items: [DirectFile]) -> some View {
        ForEach(items) { item in
            row(for: item)
        }
        if searchListing.hasMore {
            loadMoreButton(loading: searchingMore,
                           disabled: searchingMore || searchLoadingGeneration != nil) {
                Task { await searchMore() }
            }
        }
    }

    @ViewBuilder
    private func searchResultFooter(_ items: [DirectFile]) -> some View {
        if searchListing.hasLoadedOnce && !items.isEmpty {
            Text(searchSummaryText)
        }
    }

    // MARK: 目录 Section

    private var directorySection: some View {
        let items = visibleItems
        return Section {
            directoryRows(items)
        } header: {
            directoryHeader(items)
        } footer: {
            directoryFooter(items)
        }
    }

    @ViewBuilder
    private func directoryRows(_ items: [DirectFile]) -> some View {
        ForEach(items) { item in
            row(for: item)
        }
        if listing.hasMore {
            loadMoreButton(loading: loadingMore,
                           disabled: loadingMore || isLoading) {
                Task { await loadMore() }
            }
        }
    }

    @ViewBuilder
    private func directoryHeader(_ items: [DirectFile]) -> some View {
        if listing.hasLoadedOnce && !listing.items.isEmpty {
            Text(items.isEmpty ? "当前筛选下没有已加载的项目" : "显示 \(items.count) 项")
        }
    }

    @ViewBuilder
    private func directoryFooter(_ items: [DirectFile]) -> some View {
        if listing.hasLoadedOnce {
            Text(DirectoryListNotice.summary(mode: sortMode,
                                             loaded: listing.items.count,
                                             visible: items.count,
                                             filtered: filter != .all,
                                             total: listing.total))
        }
    }

    /// 列表底部「加载更多」按钮：`loading` 只控制转圈（与原来一致），`disabled` 控制是否禁用
    private func loadMoreButton(loading: Bool, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Spacer()
                if loading { ProgressView() } else { Text("加载更多") }
                Spacer()
            }
        }
        .disabled(disabled)
    }

    // MARK: 标题 / 搜索

    private var titledList: some View {
        listContent
            .navigationTitle(name)
            .navigationBarTitleDisplayMode(.inline)
    }

    private var searchableList: some View {
        titledList
            .searchable(text: $query, prompt: "搜索当前目录")
            .searchScopes($searchScope) {
                Text("当前目录").tag(0)
                Text("全盘").tag(1)
            }
    }

    private var submittedSearchList: some View {
        searchableList
            .onSubmit(of: .search) {
                Task { await doSearch() }
            }
    }

    // MARK: 输入 / 作用域 / 账号变化

    private var queryObservedList: some View {
        submittedSearchList
            .onChange(of: query) { _, value in
                handleQueryChange(value)
            }
            .onChange(of: searchScope) { _, _ in
                handleSearchScopeChange()
            }
    }

    private func handleQueryChange(_ value: String) {
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 清空搜索：丢弃结果，同时用新的状态让在途搜索响应的 generation 失效
            searchActive = false
            searchListing = DirectoryListingState()
            searchLoadingGeneration = nil
            searchingMore = false
        }
    }

    private func handleSearchScopeChange() {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task { await doSearch() }
        }
    }

    private var accountObservedList: some View {
        queryObservedList
            .onChange(of: accountKey) { _, newAccount in
                resetForAccountChange(newAccount)
            }
    }

    // MARK: 工具栏

    private var toolbarList: some View {
        accountObservedList
            .toolbar {
                selectionToolbarItem
                newFolderToolbarItem
                sortToolbarItem
                filterToolbarItem
            }
    }

    private var selectionToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if selectionMode || hasVisibleItems {
                Button(selectionMode ? "完成" : "多选") {
                    toggleSelectionMode()
                }
            }
        }
    }

    private var newFolderToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    newFolderName = ""
                    showNewFolder = true
                } label: {
                    Label("新建文件夹", systemImage: "folder.badge.plus")
                }
                Button {
                    // 工具栏刷新：绕过缓存，直接向服务端取第一页
                    Task { await load(reset: true, bypassCache: true) }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            } label: {
                Image(systemName: "plus.circle")
            }
        }
    }

    private var sortToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("排序（仅已加载项目）", selection: $sortMode) {
                    ForEach(FileSortMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down.circle")
            }
        }
    }

    private var filterToolbarItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("筛选", selection: $filter) {
                    ForEach(FileFilter.allCases, id: \.self) { item in
                        Text(item.label).tag(item)
                    }
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
        }
    }

    // MARK: 下拉刷新 / 初次加载

    private var refreshableList: some View {
        toolbarList
            .refreshable {
                await refreshList()
            }
            .safeAreaInset(edge: .bottom) {
                if selectionMode { batchBar }
            }
            .task(id: reloadToken) {
                await reloadForCurrentContext()
            }
    }

    private func refreshList() async {
        // 下拉刷新一律绕过内存缓存
        if searchActive {
            await doSearch()
        } else {
            await load(reset: true, bypassCache: true)
        }
    }

    // MARK: 播放列表 / 播放历史观察

    private var playlistObservedList: some View {
        refreshableList
            // 播放列表切集请求（上一集 / 下一集 / 自动下一集）：由这里重新解析直链并替换播放目标。
            // 请求只可能来自播放页里的控件（手动）或 LocalPlayerView 在 `session.ended` 时调用
            // `notifyPlaybackEnded(pickcode:)`（自动下一集）；不再根据播放历史里的 completed 猜测。
            .onChange(of: playlistBridge.pendingRequest) { _, request in
                if let request { handlePlaylistRequest(request) }
            }
            // 打开新的播放目标时：不是从播放列表切集进来的（例如播放历史里点一条）就清空队列
            .onChange(of: target?.pickcode) { _, newPickcode in
                syncPlaylistTarget(newPickcode)
            }
    }

    private func syncPlaylistTarget(_ newPickcode: String?) {
        guard let newPickcode else { return }
        if playlistBridge.currentPickcode != newPickcode {
            playlistBridge.load(queue: .empty, startingAt: newPickcode)
        }
    }

    private var accountPlaylistObservedList: some View {
        playlistObservedList
            // 切换账号：清空播放列表状态并重新同步「自动下一集」开关
            .onChange(of: accountKey) { _, _ in
                playlistBridge.reset()
                playlistBridge.refreshPlayMode()
            }
            .onAppear {
                // 每次回到云盘页面都同步当前账号的播放历史（仅读本地 UserDefaults）
                if cid == "0" { historyStore.reload() }
            }
    }

    // MARK: 播放入口宿主 / 解析中遮罩

    private var backgroundHostedList: some View {
        accountPlaylistObservedList
            .background { historyHost }
    }

    /// 始终存在的隐藏宿主：承载播放历史 sheet 与失败提示，
    /// 避免和本视图已有的动作面板 / 移动文件夹 sheet 抢同一个 presentation 通道。
    private var historyHost: some View {
        Color.clear
            .sheet(isPresented: $showHistory, onDismiss: {
                playPendingHistory()
            }) {
                historySheet()
            }
            .alert(playbackErrorTitle, isPresented: playbackErrorPresented) {
                Button("好", role: .cancel) { playbackError = nil }
            } message: {
                Text(playbackError ?? "")
            }
    }

    private var overlayedList: some View {
        backgroundHostedList
            .overlay { resolvingOverlay }
    }

    @ViewBuilder
    private var resolvingOverlay: some View {
        if resolving {
            ZStack {
                Color.black.opacity(0.25).ignoresSafeArea()
                VStack(spacing: 10) {
                    ProgressView()
                    Text(resolvingName)
                        .font(.caption2)
                        .lineLimit(1)
                        .frame(maxWidth: 220)
                }
                .padding(20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    // MARK: 播放页（全屏）

    private var playerPresentedList: some View {
        overlayedList
            .fullScreenCover(item: $target, onDismiss: {
                // 播放页真正关闭（不是切集）时清空队列
                if target == nil {
                    playlistBridge.reset()
                }
            }) { item in
                // `.id(item.id)`：切集时换一个新的 PlayerTarget（新 UUID），播放页连同旧播放器一起销毁
                // （onDisappear 里 stopPlayback + 保存进度），新播放页用这次重新解析的直链重新起播。
                playerCover(for: item)
            }
    }

    private func playerCover(for item: PlayerTarget) -> some View {
        LocalPlayerView(title: item.title, url: item.url, pickcode: item.pickcode)
            .id(item.id)
            .environment(playlistBridge)
    }

    // MARK: 文件动作面板 / 重命名

    private var actionSheetPresentedList: some View {
        playerPresentedList
            .sheet(item: $actionTarget, onDismiss: {
                performPendingAction()
            }) { item in
                actionSheet(for: item)
            }
    }

    private func actionSheet(for item: DirectFile) -> some View {
        FileActionSheet(item: item,
                        onRename: { requestFileAction(.rename, for: item) },
                        onMove: { requestFileAction(.move, for: item) },
                        onDelete: { requestFileAction(.delete, for: item) })
    }

    private var renamePresentedList: some View {
        actionSheetPresentedList
            .alert("重命名", isPresented: renamePresented) {
                TextField("名称", text: $renameText)
                Button("确定") { commitRename() }
                Button("取消", role: .cancel) { renameTarget = nil }
            }
    }

    // MARK: 新建文件夹 / 删除 / 移动

    private var newFolderPresentedList: some View {
        renamePresentedList
            .alert("新建文件夹", isPresented: $showNewFolder) {
                TextField("名称", text: $newFolderName)
                Button("创建") { createFolder() }
                Button("取消", role: .cancel) {}
            }
    }

    private var deletePresentedList: some View {
        newFolderPresentedList
            .confirmationDialog("删除这个项目？",
                                isPresented: deletePresented,
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) { commitDelete() }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text(deleteTarget?.name ?? "")
            }
            .confirmationDialog("删除选中的 \(selectedItems.count) 个项目？",
                                isPresented: $batchDeleteConfirm,
                                titleVisibility: .visible) {
                Button("删除 \(selectedItems.count) 个项目", role: .destructive) { commitBatchDelete() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后不可撤销（可在 115 回收站找回）。")
            }
    }

    // MARK: presentation 用的 Bool 绑定（原来内联在 body 里的 Binding(get:set:)）

    private var playbackErrorPresented: Binding<Bool> {
        Binding(get: { playbackError != nil },
                set: { newValue in if !newValue { playbackError = nil } })
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { renameTarget != nil },
                set: { newValue in if !newValue { renameTarget = nil } })
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { deleteTarget != nil },
                set: { newValue in if !newValue { deleteTarget = nil } })
    }

    private var destinationPresented: Binding<Bool> {
        Binding(get: { destinationRequest != nil },
                set: { newValue in if !newValue { destinationRequest = nil } })
    }

    // MARK: - 派生状态

    /// 账号指纹（Cookie 的不可逆摘要）：直接复用 AuthStore 缓存值，用于内存缓存隔离
    private var accountKey: String {
        auth.directoryAccountKey
    }

    /// 进入目录 / 切换账号时触发自动初载
    private var reloadToken: String {
        accountKey + "|" + cid
    }

    private var isLoading: Bool {
        loadingGeneration != nil
    }

    private var currentSourceItems: [DirectFile] {
        searchActive ? searchListing.items : listing.items
    }

    private func matchesFilter(_ item: DirectFile) -> Bool {
        switch filter {
        case .all: return true
        case .video: return item.isVideo
        case .folder: return item.isDir
        }
    }

    private var hasVisibleItems: Bool {
        currentSourceItems.contains(where: matchesFilter)
    }

    private var visibleItemCount: Int {
        if filter == .all { return currentSourceItems.count }
        return currentSourceItems.reduce(0) { $0 + (matchesFilter($1) ? 1 : 0) }
    }

    /// 当前显示（筛选 + 排序）的项目。排序永远只作用于已加载到本地的项目。
    private var visibleItems: [DirectFile] {
        let source = currentSourceItems
        let filtered: [DirectFile]
        switch filter {
        case .all: filtered = source
        case .video: filtered = source.filter { $0.isVideo }
        case .folder: filtered = source.filter { $0.isDir }
        }
        return FileSorter.sorted(filtered, by: sortMode)
    }

    private func prewarmPlayerIfNeeded(delayed: Bool) {
        guard !AetherPlayerViewController.hasPrewarmed else { return }
        Task(priority: .utility) {
            if delayed {
                if RuntimeEnvironment.isContainer {
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                } else {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
            }
            await AetherPlayerViewController.prewarm()
        }
    }

    // MARK: - 继续观看 / 播放历史（仅本地，和目录列表完全独立）

    private var historyStore: PlaybackHistoryStore { .shared }

    /// 首页展示的继续观看条目（最多 5 条）；不做缓存、不保存直链
    private var continueEntries: [PlaybackHistoryEntry] {
        ContinueWatching.entries(from: historyStore.entries)
    }

    private var showsContinueWatching: Bool {
        ContinueWatching.shouldShow(cid: cid, searching: searchActive, entries: historyStore.entries)
    }

    @ViewBuilder
    private var continueWatchingSection: some View {
        Section {
            if continueEntries.isEmpty {
                Text("暂无未看完的视频")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(continueEntries) { entry in
                    Button {
                        playHistoryEntry(entry)
                    } label: {
                        ContinueWatchingRow(entry: entry)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            historyStore.remove(pickcode: entry.pickcode)
                        } label: {
                            Label("从历史中移除", systemImage: "trash")
                        }
                    }
                }
            }

            Button {
                showHistory = true
            } label: {
                Label("查看全部历史", systemImage: "clock.arrow.circlepath")
            }
        } header: {
            Text("继续观看")
        } footer: {
            Text("所有播放记录只保存在本机；点击条目时重新解析播放地址。")
        }
    }

    /// 播放历史 sheet（可直接复用 PlaybackHistoryListView）
    private func historySheet() -> some View {
        NavigationStack {
            PlaybackHistoryListView { entry in
                pendingHistoryEntry = entry
                showHistory = false
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { showHistory = false }
                }
            }
        }
    }

    private var listingSummaryText: String {
        DirectoryListNotice.summary(mode: sortMode,
                                    loaded: listing.items.count,
                                    visible: visibleItems.count,
                                    filtered: filter != .all,
                                    total: listing.total)
    }

    private var searchSummaryText: String {
        DirectoryListNotice.sortScope(mode: sortMode, loaded: searchListing.items.count)
            + (sortMode.isSorted ? " · " + DirectoryListNotice.timeSortUnavailable : "")
    }

    private func invalidateCache(_ cids: [String]) {
        let account = accountKey
        guard !account.isEmpty else { return }
        DirectoryCache.shared.invalidate(account: account, cids: cids)
    }

    /// 切换账号：立刻丢掉上一个账号的全部内存状态（列表、搜索、在途请求标记），
    /// 并让缓存只保留新账号的条目。切换账号绝不会展示上一个账号的文件。
    private func resetForAccountChange(_ newAccount: String) {
        listing = DirectoryListingState()
        loadingGeneration = nil
        loadingMore = false
        searchListing = DirectoryListingState()
        searchActive = false
        searchLoadingGeneration = nil
        searchingMore = false
        query = ""
        error = nil
        selectionMode = false
        selectedItems.removeAll()
        batchDeleteConfirm = false
        destinationRequest = nil
        if newAccount.isEmpty {
            DirectoryCache.shared.removeAll()
        } else {
            DirectoryCache.shared.retainOnly(account: newAccount)
        }
    }

    private func reloadForCurrentContext() async {
        let account = accountKey
        guard !account.isEmpty else {
            resetForAccountChange("")
            return
        }
        driveFavorites.reload(account: account)
        // 读取「继续观看」前先同步当前账号的播放历史（仅本地 UserDefaults）
        if cid == "0" { historyStore.reload() }
        // 初载 / 回到目录 / 换账号：优先用短期缓存，缓存过期或未命中才请求服务端
        await load(reset: true, bypassCache: false)
        if searchActive {
            // 搜索进行中时上下文刷新：重新按当前关键词搜索（generation 保证旧响应被丢弃）
            await doSearch()
        }
    }

    @ViewBuilder
    private func row(for item: DirectFile) -> some View {
        if selectionMode {
            Button {
                toggleSelection(item)
            } label: {
                selectionRow(item)
            }
            .buttonStyle(.plain)
        } else if item.isDir {
            NavigationLink(value: DirRoute(id: item.id, name: item.name)) {
                FolderRow(name: item.name)
            }
            .contextMenu { menu(for: item) }
        } else {
            Button {
                handleTap(item)
            } label: {
                FileRow(item: item)
            }
            .buttonStyle(.plain)
            .contextMenu { menu(for: item) }
        }
    }

    private func selectionRow(_ item: DirectFile) -> some View {
        HStack(spacing: 10) {
            Image(systemName: selectedItems[item.id] != nil ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundStyle(selectedItems[item.id] != nil ? Color.accentColor : Color.secondary)
            if item.isDir {
                FolderRow(name: item.name)
            } else {
                FileRow(item: item)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func menu(for item: DirectFile) -> some View {
        Button {
            renameTarget = item
            renameText = item.name
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button {
            destinationRequest = DestinationRequest(kind: .move, items: [item])
        } label: {
            Label("移动到…", systemImage: "folder")
        }
        Divider()
        Button(role: .destructive) {
            deleteTarget = item
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    // MARK: - 目录加载（缓存 + 竞态防护）

    /// 重置加载（下拉刷新 / 工具栏刷新 / 进入目录 / 写操作后刷新）。
    /// `bypassCache == true` 时一定绕过内存缓存；否则命中未过期的缓存就直接用，不发请求。
    /// 每次调用都会推进 generation：任何旧请求（刷新前的加载更多、上一次刷新）回来都会被丢弃。
    private func load(reset: Bool, bypassCache: Bool = false) async {
        guard reset else { return }
        let account = accountKey
        guard !account.isEmpty else { return }
        let generation = listing.beginReset(accountKey: account, scope: cid)
        // 旧的「加载更多」随 generation 一起作废
        loadingMore = false
        loadingGeneration = generation

        if !bypassCache, let cached = DirectoryCache.shared.get(account: account, cid: cid) {
            guard !Task.isCancelled else {
                finishReset(generation)
                return
            }
            guard accountKey == account, listing.generation == generation, listing.scope == cid else { return }
            // 缓存命中的回调同样要过 generation 检查，避免覆盖更新的结果
            if listing.applyCached(cached, generation: generation) {
                error = nil
                if listing.items.contains(where: { $0.isPlayable }) {
                    prewarmPlayerIfNeeded(delayed: true)
                }
            }
            finishReset(generation)
            return
        }

        do {
            let result = try await auth.api.files(cid: cid, offset: 0, limit: pageSize)
            if Task.isCancelled {
                finishReset(generation)
                return
            }
            // 响应回来后重新核对：请求期间可能已经换账号 / 换目录 / 又开始了一次刷新
            guard accountKey == account, listing.generation == generation, listing.scope == cid else { return }
            let page = DirectoryPageResult(items: result.items, total: result.total)
            if listing.apply(page: page, generation: generation, reset: true) {
                DirectoryCache.shared.store(account: account,
                                            cid: cid,
                                            items: listing.items,
                                            total: listing.total,
                                            serverOffset: listing.serverOffset)
                error = nil
                if listing.items.contains(where: { $0.isPlayable }) {
                    prewarmPlayerIfNeeded(delayed: true)
                }
            }
            finishReset(generation)
        } catch {
            if Task.isCancelled {
                finishReset(generation)
                return
            }
            // 过期请求的失败不能覆盖新查询的结果；失败时保留已有列表，只展示错误文案
            guard listing.generation == generation, accountKey == account else { return }
            self.error = auth.message(for: error)
            finishReset(generation)
        }
    }

    /// 加载更多：offset 用「服务端已取数量」（serverOffset），不是本地筛选/排序/去重后的数量。
    private func loadMore() async {
        let account = accountKey
        guard !account.isEmpty, !searchActive, !loadingMore, loadingGeneration == nil else { return }
        // 只给当前账号、当前目录、且已落地第一页的列表续页
        guard listing.accountKey == account, listing.scope == cid, listing.hasMore else { return }
        let generation = listing.generation
        let offset = listing.serverOffset
        loadingMore = true
        do {
            let result = try await auth.api.files(cid: cid, offset: offset, limit: pageSize)
            if Task.isCancelled {
                finishLoadMore(generation)
                return
            }
            guard accountKey == account,
                  listing.generation == generation,
                  listing.scope == cid else { return }
            let page = DirectoryPageResult(items: result.items, total: result.total)
            if listing.apply(page: page, generation: generation, reset: false, requestedOffset: offset) {
                error = nil
                if result.items.contains(where: { $0.isPlayable }) {
                    prewarmPlayerIfNeeded(delayed: true)
                }
            }
            finishLoadMore(generation)
        } catch {
            if Task.isCancelled {
                finishLoadMore(generation)
                return
            }
            guard listing.generation == generation, accountKey == account else { return }
            self.error = auth.message(for: error)
            finishLoadMore(generation)
        }
    }

    private func finishReset(_ generation: Int) {
        if loadingGeneration == generation { loadingGeneration = nil }
    }

    private func finishLoadMore(_ generation: Int) {
        if listing.generation == generation { loadingMore = false }
    }

    // MARK: - 搜索（同一套 generation / 游标 / 去重规则，但不缓存）

    private func doSearch() async {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else {
            searchActive = false
            searchListing = DirectoryListingState()
            searchLoadingGeneration = nil
            searchingMore = false
            return
        }
        let account = accountKey
        guard !account.isEmpty else { return }
        let scopeKey = searchScopeKey(keyword: keyword)
        let generation = searchListing.beginReset(accountKey: account, scope: scopeKey)
        searchActive = true
        searchingMore = false
        searchLoadingGeneration = generation
        let scopeCid = searchScope == 1 ? "0" : cid
        do {
            let result = try await auth.api.search(keyword: keyword, cid: scopeCid, offset: 0, limit: pageSize)
            if Task.isCancelled {
                finishSearch(generation)
                return
            }
            guard accountKey == account,
                  searchListing.generation == generation,
                  searchListing.scope == scopeKey else { return }
            let page = DirectoryPageResult(items: result.items, total: result.total)
            if searchListing.apply(page: page, generation: generation, reset: true) {
                error = nil
            }
            finishSearch(generation)
        } catch {
            if Task.isCancelled {
                finishSearch(generation)
                return
            }
            guard searchListing.generation == generation, accountKey == account else { return }
            self.error = auth.message(for: error)
            finishSearch(generation)
        }
    }

    private func searchMore() async {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, searchActive, !searchingMore else { return }
        let account = accountKey
        guard !account.isEmpty else { return }
        let scopeKey = searchScopeKey(keyword: keyword)
        // 查询词或范围已经变了，或一次新的搜索正在途中：都不发/不续旧查询的下一页
        guard searchListing.accountKey == account,
              searchListing.scope == scopeKey,
              searchListing.hasMore,
              searchLoadingGeneration == nil else { return }
        let generation = searchListing.generation
        let offset = searchListing.serverOffset
        searchingMore = true
        let scopeCid = searchScope == 1 ? "0" : cid
        do {
            let result = try await auth.api.search(keyword: keyword, cid: scopeCid, offset: offset, limit: pageSize)
            if Task.isCancelled {
                finishSearchMore(generation)
                return
            }
            guard accountKey == account,
                  searchListing.generation == generation,
                  searchListing.scope == scopeKey else { return }
            let page = DirectoryPageResult(items: result.items, total: result.total)
            if searchListing.apply(page: page, generation: generation, reset: false, requestedOffset: offset) {
                error = nil
            }
            finishSearchMore(generation)
        } catch {
            if Task.isCancelled {
                finishSearchMore(generation)
                return
            }
            guard searchListing.generation == generation, accountKey == account else { return }
            self.error = auth.message(for: error)   // 失败保留已有搜索结果
            finishSearchMore(generation)
        }
    }

    private func searchScopeKey(keyword: String) -> String {
        "search:\(searchScope):\(keyword)"
    }

    private func finishSearch(_ generation: Int) {
        if searchLoadingGeneration == generation { searchLoadingGeneration = nil }
    }

    private func finishSearchMore(_ generation: Int) {
        if searchListing.generation == generation { searchingMore = false }
    }

    // MARK: - 云端写操作（只在用户按钮确认后触发，成功后让受影响缓存失效并绕过缓存刷新）

    private func commitRename() {
        guard let target = renameTarget else { return }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard !name.isEmpty, name != target.name else { return }
        let account = accountKey
        Task {
            do {
                try await auth.api.rename(id: target.id, name: name)
                // 请求期间可能已经切换账号：旧账号的写结果不碰新账号的缓存与列表
                guard accountKey == account else { return }
                // 当前目录受影响；如果被重命名的是文件夹，它自己的子目录缓存也一并失效
                invalidateCache([cid, target.id])
                await load(reset: true, bypassCache: true)
            } catch {
                guard accountKey == account else { return }
                self.error = auth.message(for: error)
            }
        }
    }

    private func createFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let account = accountKey
        Task {
            do {
                try await auth.api.mkdir(name: name, pid: cid)
                guard accountKey == account else { return }
                invalidateCache([cid])
                await load(reset: true, bypassCache: true)
            } catch {
                guard accountKey == account else { return }
                self.error = auth.message(for: error)
            }
        }
    }

    private func commitDelete() {
        guard let target = deleteTarget else { return }
        deleteTarget = nil
        let account = accountKey
        Task {
            do {
                try await auth.api.delete(id: target.id)
                guard accountKey == account else { return }
                driveFavorites.remove(ids: [target.id])
                // 当前目录 + 被删文件夹自己的子目录缓存
                invalidateCache([cid, target.id])
                await load(reset: true, bypassCache: true)
            } catch {
                guard accountKey == account else { return }
                self.error = auth.message(for: error)
            }
        }
    }

    private func commitDestination(to destination: String) {
        guard let request = destinationRequest else { return }
        destinationRequest = nil
        let ids = request.items.map(\.id)
        guard !ids.isEmpty else { return }
        let single = request.items.first
        let account = accountKey
        Task {
            do {
                if request.kind == .move {
                    if ids.count == 1, let single {
                        try await auth.api.move(id: single.id, to: destination)
                    } else {
                        try await auth.api.move(ids: ids, to: destination)
                    }
                } else {
                    try await auth.api.copy(ids: ids, to: destination)
                }
                guard accountKey == account else { return }
                // 源目录与目标父目录都受影响；被移动文件夹自己的子目录缓存一并失效
                invalidateCache([cid, destination] + ids)
                selectedItems.removeAll()
                selectionMode = false
                await load(reset: true, bypassCache: true)
            } catch {
                guard accountKey == account else { return }
                self.error = auth.message(for: error)
            }
        }
    }

    private func commitBatchDelete() {
        let items = Array(selectedItems.values)
        let ids = items.map(\.id)
        guard !ids.isEmpty else { return }
        batchDeleteConfirm = false
        let account = accountKey
        Task {
            do {
                try await auth.api.delete(ids: ids)
                guard accountKey == account else { return }
                driveFavorites.remove(ids: Set(ids))
                invalidateCache([cid] + ids)
                selectedItems.removeAll()
                selectionMode = false
                await load(reset: true, bypassCache: true)
            } catch {
                guard accountKey == account else { return }
                self.error = auth.message(for: error)
            }
        }
    }

    private func toggleSelectionMode() {
        selectionMode.toggle()
        if !selectionMode { selectedItems.removeAll() }
    }

    private func toggleSelection(_ item: DirectFile) {
        if selectedItems[item.id] != nil {
            selectedItems.removeValue(forKey: item.id)
        } else {
            selectedItems[item.id] = item
        }
    }

    private func toggleSelectAllVisible() {
        let items = currentSourceItems.filter(matchesFilter)
        let ids = Set(items.map(\.id))
        let allSelected = !ids.isEmpty && ids.allSatisfy { selectedItems[$0] != nil }
        if allSelected {
            for id in ids { selectedItems.removeValue(forKey: id) }
        } else {
            for item in items { selectedItems[item.id] = item }
        }
    }

    private var allSelectedFavorited: Bool {
        !selectedItems.isEmpty && selectedItems.values.allSatisfy { driveFavorites.isFavorite($0.id) }
    }

    private func beginBatchDestination(_ kind: DestinationKind) {
        let items = selectedItems.values.sorted {
            $0.name.localizedCompare($1.name) == .orderedAscending
        }
        guard !items.isEmpty else { return }
        destinationRequest = DestinationRequest(kind: kind, items: items)
    }

    private var batchBar: some View {
        let count = visibleItemCount
        return VStack(spacing: 8) {
            HStack {
                Text("已选 \(selectedItems.count) 项")
                    .font(.footnote.weight(.medium))
                Spacer()
                Button(selectedItems.count == count && count > 0 ? "取消全选" : "全选") {
                    toggleSelectAllVisible()
                }
                .font(.footnote)
                .disabled(count == 0)
            }
            HStack(spacing: 0) {
                batchActionButton(title: allSelectedFavorited ? "取消收藏" : "收藏",
                                  icon: allSelectedFavorited ? "star.slash" : "star",
                                  disabled: selectedItems.isEmpty) {
                    driveFavorites.toggle(Array(selectedItems.values))
                    selectedItems.removeAll()
                    selectionMode = false
                }
                batchActionButton(title: "复制", icon: "doc.on.doc", disabled: selectedItems.isEmpty) {
                    beginBatchDestination(.copy)
                }
                batchActionButton(title: "移动", icon: "folder", disabled: selectedItems.isEmpty) {
                    beginBatchDestination(.move)
                }
                batchActionButton(title: "删除", icon: "trash", destructive: true,
                                  disabled: selectedItems.isEmpty) {
                    batchDeleteConfirm = true
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func batchActionButton(title: String, icon: String, destructive: Bool = false,
                                   disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 18))
                Text(title)
                    .font(.caption2)
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(destructive ? Color.red : Color.primary)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    /// 点击行：可播放媒体（视频/音频）走原有直链解析播放；其余类型弹出动作面板，不再无条件解析直链。
    private func handleTap(_ item: DirectFile) {
        if item.isPlayable {
            guard !item.pickcode.isEmpty else {
                error = "这个文件缺少 pickcode，无法解析播放地址"
                return
            }
            resolve(item)
        } else {
            actionTarget = item
        }
    }

    private func requestFileAction(_ action: PendingFileAction, for item: DirectFile) {
        pendingItem = item
        pendingAction = action
    }

    /// 动作面板关闭后再触发既有的重命名 / 移动 / 删除流程，避免 sheet 与 alert 同时弹出。
    private func performPendingAction() {
        guard let action = pendingAction, let item = pendingItem else { return }
        pendingAction = nil
        pendingItem = nil
        switch action {
        case .rename:
            renameText = item.name
            renameTarget = item
        case .move:
            destinationRequest = DestinationRequest(kind: .move, items: [item])
        case .delete:
            deleteTarget = item
        }
    }

    private func resolve(_ item: DirectFile) {
        guard !resolving else { return }
        prewarmPlayerIfNeeded(delayed: false)
        resolving = true
        resolvingName = item.name
        error = nil
        // 播放列表 = 当前已加载的视频（搜索中是当前搜索结果），顺序 = 当前排序（默认 115 原始顺序），
        // 与界面上的「只看文件夹 / 只看视频」筛选无关；
        // 不包含未加载的下一页，所以自动连播不会越过已加载列表 / 当前搜索范围。
        playlistBridge.load(queue: loadedVideoQueue, startingAt: item.pickcode)
        let account = accountKey
        Task {
            do {
                let url = try await auth.api.downloadURL(pickcode: item.pickcode)
                guard accountKey == account else {
                    playlistBridge.reset()
                    resolving = false
                    return
                }
                target = PlayerTarget(title: item.name, url: url, pickcode: item.pickcode)
            } catch {
                self.error = auth.message(for: error)
                playlistBridge.reset()
            }
            resolving = false
        }
    }

    // MARK: - 播放列表：上一集 / 下一集 / 自动下一集

    /// 当前可用的视频队列：搜索中只用当前搜索结果，否则只用已加载的目录条目。
    ///
    /// - **不受「只看文件夹 / 只看视频」筛选影响**：筛选只改变界面显示，队列始终是
    ///   「当前已加载的全部视频」（否则选「只看文件夹」时队列会变空，选「只看视频」时点视频才碰巧一致）；
    /// - 顺序 = 当前 `sortMode`（`.original` 就是 115 返回的原始顺序），排序只作用于已加载条目；
    /// - 不包含未加载的下一页；到队尾即停，不绕回、不加载下一页。
    private var loadedVideoQueue: PlaylistQueue {
        let source = searchActive ? searchListing.items : listing.items
        return PlaylistQueue(loadedItems: source, sortMode: sortMode)
    }

    /// 处理播放列表的切集请求（上一集 / 下一集 / 自动下一集）。
    ///
    /// 1. 每一集都用 pickcode 重新 `downloadURL` 解析直链，不复用旧直链；
    /// 2. 解析成功：先 `markPlaying` 再换一个新的 `PlayerTarget`（新 UUID）→ `.id(item.id)` 让播放页连同
    ///    旧播放器一起销毁（旧播放器 onDisappear 里 stopPlayback + 保存进度），新播放页用新直链起播；
    /// 3. 解析失败：保留当前播放（`target` 不动，不关闭播放页），只在播放器里提示失败原因，
    ///    队列与当前位置也不变，用户可以重试或手动切集。
    private func handlePlaylistRequest(_ request: PlaylistSwitchRequest) {
        guard !resolving else {
            // 上一个直链还在解析：放弃这次请求，保持当前播放
            playlistBridge.failPendingRequest(message: "正在解析上一个播放地址，请稍候再试")
            return
        }
        let wanted = request.episode.pickcode
        guard let queued = playlistBridge.queue.episodes.first(where: { $0.pickcode == wanted }) else {
            // 目标已经不在当前队列里（超出已加载列表 / 搜索范围）：丢弃请求，保持当前播放
            playlistBridge.finishPendingRequest()
            return
        }
        resolving = true
        resolvingName = queued.title
        let account = accountKey
        Task {
            do {
                let url = try await auth.api.downloadURL(pickcode: queued.pickcode)
                guard accountKey == account else {
                    // 解析期间换了账号：不切集，保持原状
                    playlistBridge.finishPendingRequest()
                    resolving = false
                    return
                }
                // 先登记当前条目再换 target：onChange(of: target?.pickcode) 看到 currentPickcode 已一致，不会把队列清空
                playlistBridge.markPlaying(pickcode: queued.pickcode)
                target = PlayerTarget(title: queued.title, url: url, pickcode: queued.pickcode)
                playlistBridge.finishPendingRequest()
            } catch {
                // 切集失败：不动 target（当前播放继续），失败原因通过 bridge.lastFailure 显示在播放页里
                playlistBridge.failPendingRequest(message: "切换到「\(queued.title)」失败：\(auth.message(for: error))")
            }
            resolving = false
        }
    }

    // MARK: - 从「继续观看」/ 播放历史播放（每次重新解析直链）

    /// 历史 sheet 收起后再触发播放（sheet 还开着时不能直接弹 fullScreenCover）
    private func playPendingHistory() {
        guard let entry = pendingHistoryEntry else { return }
        pendingHistoryEntry = nil
        playHistoryEntry(entry)
    }

    /// 播放历史条目：只从本地历史拿 pickcode / 文件名，播放地址一律重新调用
    /// `API115.downloadURL(pickcode:)` 解析，不保存也不复用任何过期直链。
    private func playHistoryEntry(_ entry: PlaybackHistoryEntry) {
        guard !resolving else { return }
        guard !entry.pickcode.isEmpty else {
            playbackError = "「\(entry.title)」缺少 pickcode，无法解析播放地址"
            return
        }
        prewarmPlayerIfNeeded(delayed: false)
        resolving = true
        resolvingName = entry.title
        error = nil
        Task { @MainActor in
            do {
                let url = try await auth.api.downloadURL(pickcode: entry.pickcode)
                // 保险起见，等 sheet / 键盘收起动画结束再弹全屏播放页
                try? await Task.sleep(nanoseconds: 250_000_000)
                target = PlayerTarget(entry: entry, url: url)
            } catch {
                playbackErrorTitle = "无法播放"
                playbackError = "无法打开「\(entry.title)」：\(auth.message(for: error))"
            }
            resolving = false
        }
    }
}

struct FolderRow: View {
    let name: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .foregroundStyle(.blue)
            Text(name).lineLimit(1)
        }
    }
}

struct FileRow: View {
    let item: DirectFile

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.kind.symbolName)
                .foregroundStyle(iconColor)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(detailText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !item.pickcode.isEmpty {
                Image(systemName: item.isPlayable ? "play.circle" : "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var iconColor: Color {
        item.isPlayable ? Color.blue : Color.secondary
    }

    private var detailText: String {
        "\(item.kind.label) · \(FileSizeText.format(item.size))"
    }
}

/// 非媒体文件（图片 / PDF / 压缩包 / 其他）的动作面板。
/// 只提供文件名与标识复制、文件信息展示，并复用已有的重命名 / 移动 / 删除流程；
/// 不解析或复制临时直链，也不提供离线下载。
struct FileActionSheet: View {
    let item: DirectFile
    let onRename: () -> Void
    let onMove: () -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var feedback: String?

    private var sizeText: String {
        FileSizeText.format(item.size)
    }

    private var pickcodeOrID: String {
        item.pickcode.isEmpty ? item.id : item.pickcode
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: item.kind.symbolName)
                            .font(.title3)
                            .foregroundStyle(.blue)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            Text("\(item.kind.label) · \(sizeText)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section("文件信息") {
                    LabeledContent("类型", value: item.kind.label)
                    LabeledContent("大小", value: sizeText)
                    LabeledContent("pickcode", value: item.pickcode.isEmpty ? "无" : item.pickcode)
                    LabeledContent("文件 ID", value: item.id)
                }

                Section {
                    Button {
                        copy(item.name, as: "文件名")
                    } label: {
                        Label("复制文件名", systemImage: "doc.on.doc")
                    }
                    Button {
                        copy(pickcodeOrID, as: item.pickcode.isEmpty ? "文件 ID" : "pickcode")
                    } label: {
                        Label("复制 pickcode / 文件 ID", systemImage: "number")
                    }
                } header: {
                    Text("复制")
                } footer: {
                    if let feedback {
                        Text(feedback).foregroundStyle(.green)
                    } else {
                        Text("只复制文件名或标识，不复制文件内容。")
                    }
                }

                Section("文件管理") {
                    Button {
                        dismiss()
                        onRename()
                    } label: {
                        Label("重命名", systemImage: "pencil")
                    }
                    Button {
                        dismiss()
                        onMove()
                    } label: {
                        Label("移动到…", systemImage: "folder")
                    }
                    Button(role: .destructive) {
                        dismiss()
                        onDelete()
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
            .navigationTitle("文件操作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func copy(_ value: String, as label: String) {
        guard !value.isEmpty else { return }
        UIPasteboard.general.string = value
        feedback = "已复制\(label)"
    }
}
