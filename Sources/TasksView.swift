import SwiftUI
import UIKit
import CryptoKit

// MARK: - DirectTask 适配纯逻辑模型

extension DirectTask: TaskRecord {
    var taskKey: String { TasksView.mergeKey(self) }
    var taskStoreKey: String { hash.isEmpty ? name : hash.lowercased() }
    var taskActionTarget: String { hash.isEmpty ? id : hash }
    var taskName: String { name }
    var taskPercent: Double { percent }
    var taskStatus: Int { status }
    var taskFinishTime: Int { finishTime }
}

struct TasksView: View {
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var deepLinkRouter = DeepLinkRouter.shared

    /// 每页条数：与 API115.tasks(page:stat:) 请求里的 page_size 保持一致（那里写死 50）
    static let pageSize = 50

    // 列表状态机（纯逻辑，见 TaskListModel.swift）
    @State private var list = TaskListState<DirectTask>(pageSize: TasksView.pageSize)
    // 完成检测（纯逻辑，见 TaskAlerts.swift）
    @State private var tracker = CompletionTracker()

    @State private var stat = 12
    @State private var busy: Busy = .idle
    /// 操作代次：每次开始/作废操作都 +1，旧操作回来发现代次变了就丢弃结果
    @State private var operationID = 0
    /// 数据代次：切换状态/登录态变化/批量写操作后 +1，在途的读请求结果一律作废
    @State private var generation = 0
    @State private var currentIdentity: LoadIdentity?
    @State private var visible = false
    @State private var consecutiveFailures = 0
    @State private var lastEscalation: TimeInterval?

    @State private var error: String?
    @State private var info: String?
    @State private var banner: String?
    @State private var bannerToken = 0
    @State private var filterQuery = ""
    @State private var selectionMode = false
    @State private var selection = TaskSelection()
    @State private var pendingDelete: DirectTask?
    @State private var pendingBatchDelete = false
    @State private var addRequest: AddTaskRequest?

    /// 本地记录的“首次观察到完成”时间（观察值，不是 115 的完成时间）
    @State private var observedTimes: [String: Double] = [:]
    @State private var timesLoaded = false

    // MARK: 类型

    private enum Busy: Equatable {
        case idle, initial, refresh, more, batch
    }

    private struct LoadIdentity: Equatable {
        let stat: Int
        let session: String
    }

    private struct RunKey: Equatable {
        let stat: Int
        let session: String
        let visible: Bool
    }

    private enum OpResult: Equatable {
        case ok, failed, skipped, cancelled
    }

    private struct FirstPollResult {
        var result: OpResult = .skipped
        var vanished: [String] = []
        var authoritative = false
    }

    private struct WindowResult {
        var result: OpResult = .skipped
        var vanished: [String] = []
        var authoritative = false
    }

    private func consumePendingDeepLink(_ request: DeepLinkRouter.PendingAdd? = nil) {
        guard let pending = request ?? deepLinkRouter.pendingAdd else { return }
        deepLinkRouter.consume(pending)
        addRequest = AddTaskRequest(seed: pending.seed)
    }

    /// 新建云下载的请求：item 驱动 sheet，把预填内容随请求一起带过去，避免「先设 seed 再布尔置真」的时序问题
    private struct AddTaskRequest: Identifiable {
        let id = UUID()
        let seed: String
    }

    // MARK: - 视图

    var body: some View {
        List {
            Section {
                Picker("状态", selection: $stat) {
                    Text("进行中").tag(12)
                    Text("已完成").tag(11)
                    Text("失败").tag(9)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                .listRowBackground(Color.clear)
                .disabled(busy == .batch)
            }

            Section {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("按名称筛选已加载的任务", text: $filterQuery)
                        .font(.footnote)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !filterQuery.isEmpty {
                        Button {
                            filterQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if let banner {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                        Text(banner)
                            .font(.footnote)
                        Spacer()
                        Button {
                            self.banner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if let error {
                Section {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if let info {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                        Text(info)
                            .font(.footnote)
                        Spacer()
                        Button {
                            self.info = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if filteredTasks.isEmpty && busy == .initial {
                Section {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .padding(.vertical, 24)
                }
            } else if filteredTasks.isEmpty && error == nil {
                Section {
                    Text(filteredTasks.isEmpty && !filterQuery.isEmpty ? "没有匹配的已加载任务" : emptyText)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                ForEach(filteredTasks) { task in
                    row(task)
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            if !selectionMode {
                                swipeLeadingActions(task)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if !selectionMode {
                                Button(role: .destructive) {
                                    pendingDelete = task
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                }
            }

            if list.hasMore && !list.items.isEmpty {
                Section {
                    Button {
                        Task { await loadMore() }
                    } label: {
                        HStack {
                            Spacer()
                            if busy == .more {
                                ProgressView()
                            } else {
                                Text("加载更多（已加载 \(list.loadedPages) 页 / \(list.items.count) 条）")
                                    .font(.footnote)
                            }
                            Spacer()
                        }
                    }
                    .disabled(busy != .idle)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("任务")
        .refreshable { await manualRefresh() }
        .safeAreaInset(edge: .bottom) {
            if selectionMode { batchBar }
        }
        .toolbar { toolbarContent }
        .sheet(item: $addRequest) { request in
            AddTaskSheet(seed: request.seed)
                .environmentObject(auth)
        }
        .confirmationDialog("删除这个任务？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除任务", role: .destructive) {
                if let task = pendingDelete { act(task, .delete) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("\(pendingDelete?.name ?? "")\n只删除任务记录，不会删除源文件或已下载的文件。")
        }
        .confirmationDialog("删除选中的 \(plannedDeleteCount) 个任务？",
                            isPresented: $pendingBatchDelete,
                            titleVisibility: .visible) {
            Button("确认删除 \(plannedDeleteCount) 个任务", role: .destructive) {
                runBatch(.delete)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只删除 115 离线下载里的任务记录，不会删除云端源文件，也不会删除已下载到本地的文件。删除后不可撤销。")
        }
        .task(id: RunKey(stat: stat, session: sessionKey, visible: visible)) {
            await runLoop()
        }
        .onAppear {
            visible = true
            if !timesLoaded {
                observedTimes = TaskCompletionStore.all(account: accountKey, fallbackAccounts: legacyAccountKeys)
                timesLoaded = true
            }
            consumePendingDeepLink()
        }
        .onDisappear { visible = false }
        .onChange(of: deepLinkRouter.pendingAdd) { _, request in
            consumePendingDeepLink(request)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, visible, auth.isLoggedIn else { return }
            Task { await foregroundRefresh() }
        }
        .onChange(of: filterQuery) { _, _ in
            // 筛选变了：把已不在当前可见结果里的选择去掉，避免“选中了看不见的东西”
            selection.prune(valid: Set(filteredTasks.map { $0.taskKey }))
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if !list.items.isEmpty {
                Button(selectionMode ? "完成" : "多选") {
                    selectionMode.toggle()
                    if !selectionMode { selection.clear() }
                }
                .disabled(busy == .batch)
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                addRequest = AddTaskRequest(seed: "")
            } label: {
                Image(systemName: "plus")
            }
            .disabled(busy != .idle || selectionMode)
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                addFromClipboard()
            } label: {
                Image(systemName: "doc.on.clipboard")
            }
            .disabled(busy != .idle || selectionMode)
        }
    }

    private var batchBar: some View {
        VStack(spacing: 6) {
            HStack {
                Text("已选 \(selection.count)/\(TaskSelection.limit)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                if busy == .batch {
                    ProgressView().controlSize(.small)
                }
                Button("全选当前") {
                    let keys = filteredTasks.map { $0.taskKey }
                    selection.selectAll(in: keys)
                    if selection.count >= TaskSelection.limit {
                        info = "一次最多选择 \(TaskSelection.limit) 个任务"
                    }
                }
                .font(.footnote)
                .disabled(busy != .idle || selection.isFull)
            }
            HStack(spacing: 10) {
                ForEach(BatchPlanner.allowedActions(stat: stat), id: \.rawValue) { action in
                    Button(role: action == .delete ? ButtonRole.destructive : ButtonRole?.none) {
                        if action == .delete {
                            pendingBatchDelete = true
                        } else {
                            runBatch(action)
                        }
                    } label: {
                        Text(action.title)
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy != .idle || selection.isEmpty)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var emptyText: String {
        switch stat {
        case 11: return "暂无已完成记录"
        case 9: return "暂无失败记录"
        default: return "暂无进行中的任务"
        }
    }

    private var sessionKey: String { accountKey }

    /// 账号标识：115 UID 的 SHA256 短摘要（只用于本地存储桶名，不落盘任何 UID/凭据原文）。
    /// 不同 UID 不会因为 `_R2_…` 尾段相同而撞桶；未登录时为空串（单独的匿名桶）。
    private var accountKey: String {
        guard auth.isLoggedIn else { return "" }
        let uid = auth.api.userId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uid.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(uid.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 旧版本（本分支早期构建）曾用 `uidSuffix` 作为存储桶名：仅用于把那种 scoped 记录迁移到摘要桶
    private var legacyAccountKeys: [String] {
        guard auth.isLoggedIn else { return [] }
        let suffix = auth.uidSuffix
        return suffix.isEmpty || suffix == "无" ? [] : [suffix]
    }

    private var filteredTasks: [DirectTask] {
        guard !filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return list.items }
        return list.items.filter { TaskFilter.matches(name: $0.name, query: filterQuery) }
    }

    private var plannedDeleteCount: Int {
        BatchPlanner.plan(action: .delete, stat: stat, items: list.items,
                          selectedKeys: Set(selection.keys)).count
    }

    @ViewBuilder
    private func row(_ task: DirectTask) -> some View {
        let content = TaskRow(task: task, completion: completionInfo(for: task))
        if selectionMode {
            Button {
                toggleSelection(task)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: selection.contains(task.taskKey) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selection.contains(task.taskKey) ? Color.accentColor : Color.secondary)
                    content
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            content
        }
    }

    @ViewBuilder
    private func swipeLeadingActions(_ task: DirectTask) -> some View {
        if stat == 11 || stat == 9 {
            Button {
                act(task, .retry)
            } label: {
                Label(stat == 11 ? "重下" : "重试", systemImage: "arrow.clockwise")
            }
            .tint(.green)
        } else {
            Button {
                act(task, .pause)
            } label: {
                Label("暂停", systemImage: "pause.fill")
            }
            .tint(.orange)
            Button {
                act(task, .resume)
            } label: {
                Label("继续", systemImage: "play.fill")
            }
            .tint(.green)
        }
    }

    // MARK: - 主循环（随 stat / 登录态 / 可见性变化重启，旧任务自动取消）

    private func runLoop() async {
        guard visible else { return }
        guard auth.isLoggedIn else {
            // 退出登录：清空列表与本地展示状态，旧请求结果全部作废
            generation &+= 1
            operationID &+= 1
            busy = .idle
            currentIdentity = nil
            list.clear()
            tracker.reset()
            observedTimes = [:]
            timesLoaded = true
            selection.clear()
            selectionMode = false
            pendingDelete = nil
            pendingBatchDelete = false
            info = nil
            error = nil
            banner = nil
            consecutiveFailures = 0
            lastEscalation = nil
            return
        }
        let identity = LoadIdentity(stat: stat, session: sessionKey)
        // 新的运行开始：作废一切更早的操作与请求
        generation &+= 1
        operationID &+= 1
        busy = .idle
        let gen = generation

        if currentIdentity != identity {
            currentIdentity = identity
            list.clear()
            selection.clear()
            selectionMode = false
            filterQuery = ""
            pendingDelete = nil
            pendingBatchDelete = false
            info = nil
            error = nil
            banner = nil
            consecutiveFailures = 0
            lastEscalation = nil
            // 换列表/换登录态：完成检测基线重建，不能把旧列表的历史当成“新完成”
            tracker.reset()
            // 观察值按账号隔离：换账号/退出登录后换成该账号自己的记录
            observedTimes = TaskCompletionStore.all(account: accountKey, fallbackAccounts: legacyAccountKeys)
            timesLoaded = true
            await initialLoad(gen: gen, identity: identity)
        } else {
            // 回到前台/重新出现：轻量刷新第一页，保留已加载的后续页
            let first = await firstPageRefresh(gen: gen, identity: identity)
            consecutiveFailures = first.result == .failed ? 1 : 0
            await followUp(first, gen: generation, identity: identity)
        }

        guard stat == 12, visible else { return }
        while !Task.isCancelled && visible && currentIdentity == identity {
            let delay = PollPolicy.interval(consecutiveFailures: consecutiveFailures)
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { break }
            guard visible, stat == 12, auth.isLoggedIn,
                  scenePhase == .active,
                  UIApplication.shared.applicationState == .active,
                  currentIdentity == identity else { continue }
            guard busy == .idle else { continue }
            let first = await firstPageRefresh(gen: generation, identity: identity)
            switch first.result {
            case .ok: consecutiveFailures = 0
            case .failed: consecutiveFailures += 1
            default: break
            }
            await followUp(first, gen: generation, identity: identity)
        }
    }

    /// 轻量第一页刷新之后：需要时升级为覆盖窗口刷新，或去已完成列表验证真实完成
    private func followUp(_ first: FirstPollResult, gen: Int, identity: LoadIdentity) async {
        guard visible, currentIdentity == identity, gen == generation else { return }
        let pending = first.vanished.filter { tracker.wasKnownUnfinished($0) }
        guard !pending.isEmpty else { return }

        if !first.authoritative && list.loadedPages > 1 {
            // 第一页有旧任务消失，但第一页已满 → 可能是被新任务挤到第二页，也可能真的完成/删除。
            // 只有覆盖窗口刷新才能确定，且带冷却，避免频繁升级成多请求。
            let now = Date().timeIntervalSince1970
            if PollPolicy.canEscalate(lastEscalation: lastEscalation, now: now) {
                lastEscalation = now
                // 覆盖整个已加载窗口：权威结果才不会把窗口外的已加载行误删
                let pages = PollPolicy.escalationPages(loadedPages: list.loadedPages)
                let result = await windowRefresh(pages: pages, gen: gen, identity: identity)
                switch result.result {
                case .ok: consecutiveFailures = 0
                case .failed: consecutiveFailures += 1
                default: break
                }
                if result.authoritative {
                    await verifyCompletion(candidates: result.vanished, gen: gen, identity: identity)
                }
            }
            return
        }
        if first.authoritative {
            await verifyCompletion(candidates: first.vanished, gen: gen, identity: identity)
        }
    }

    // MARK: - 加载

    /// 从第一页重新加载（切换状态 / 登录态变化后的首次加载）
    private func initialLoad(gen: Int, identity: LoadIdentity) async {
        guard busy == .idle, identity == currentIdentity, gen == generation else { return }
        operationID &+= 1
        let op = operationID
        busy = .initial
        defer { if operationID == op { busy = .idle } }
        do {
            let page1 = try await auth.api.tasks(page: 1, stat: identity.stat)
            guard isCurrent(gen: gen, identity: identity) else { return }
            list.applyInitial(page1: page1)
            error = nil
            let events = tracker.observe(page1, stat: identity.stat)
            handle(events: events, haptic: false)
            syncSelection()
        } catch {
            guard isCurrent(gen: gen, identity: identity) else { return }
            self.error = auth.message(for: error)
        }
    }

    /// 手动下拉刷新 / 回到前台触发：覆盖已加载窗口（页数有上限）
    private func manualRefresh() async {
        guard auth.isLoggedIn, busy == .idle else { return }
        let identity = LoadIdentity(stat: stat, session: sessionKey)
        if currentIdentity != identity {
            // 身份已变但 .task(id:) 还没跑：交给 runLoop
            return
        }
        let gen = generation
        let pages = PollPolicy.pages(loadedPages: list.loadedPages, manual: true)
        let result = await windowRefresh(pages: pages, gen: gen, identity: identity)
        switch result.result {
        case .ok: consecutiveFailures = 0
        case .failed: consecutiveFailures += 1
        default: break
        }
        if result.authoritative {
            await verifyCompletion(candidates: result.vanished, gen: gen, identity: identity)
        }
    }

    /// 回到前台：轻量刷新第一页即可（看不到 N 页就不打 N 个请求）
    private func foregroundRefresh() async {
        guard auth.isLoggedIn, busy == .idle else { return }
        let identity = LoadIdentity(stat: stat, session: sessionKey)
        guard identity == currentIdentity, visible else { return }
        let gen = generation
        let first = await firstPageRefresh(gen: gen, identity: identity)
        switch first.result {
        case .ok: consecutiveFailures = 0
        case .failed: consecutiveFailures += 1
        default: break
        }
        await followUp(first, gen: gen, identity: identity)
    }

    /// 只拉第一页：第一页覆盖区以服务端顺序为准，已加载的尾部页保留
    private func firstPageRefresh(gen: Int, identity: LoadIdentity) async -> FirstPollResult {
        guard busy == .idle, identity == currentIdentity, gen == generation else {
            return FirstPollResult(result: .skipped)
        }
        operationID &+= 1
        let op = operationID
        busy = .refresh
        defer { if operationID == op { busy = .idle } }
        do {
            let page1 = try await auth.api.tasks(page: 1, stat: identity.stat)
            guard isCurrent(gen: gen, identity: identity) else { return FirstPollResult(result: .cancelled) }
            let outcome = list.applyFirstPage(page1)
            self.error = nil
            let events = tracker.observe(page1, stat: identity.stat)
            handle(events: events, haptic: true)
            syncSelection()
            switch outcome {
            case .authoritativeComplete(let vanished):
                return FirstPollResult(result: .ok, vanished: vanished, authoritative: true)
            case .merged(let vanished):
                return FirstPollResult(result: .ok, vanished: vanished, authoritative: false)
            }
        } catch {
            guard isCurrent(gen: gen, identity: identity) else { return FirstPollResult(result: .cancelled) }
            let message = auth.message(for: error)
            if !auth.isLoggedIn { return FirstPollResult(result: .cancelled) }
            self.error = message
            return FirstPollResult(result: .failed)
        }
    }

    /// 完整刷新已加载窗口（pages 页）：全部成功时以服务端顺序结果为权威；部分失败保留旧窗口
    private func windowRefresh(pages: Int, gen: Int, identity: LoadIdentity) async -> WindowResult {
        guard busy == .idle, identity == currentIdentity, gen == generation, pages > 0 else {
            return WindowResult(result: .skipped)
        }
        operationID &+= 1
        let op = operationID
        busy = .refresh
        defer { if operationID == op { busy = .idle } }

        var fetched: [Int: [DirectTask]] = [:]
        var failureMessage: String?
        var cancelled = false
        for p in 1...pages {
            if Task.isCancelled || gen != generation || identity != currentIdentity {
                cancelled = true
                break
            }
            do {
                let items = try await auth.api.tasks(page: p, stat: identity.stat)
                if Task.isCancelled || gen != generation || identity != currentIdentity {
                    cancelled = true
                    break
                }
                fetched[p] = items
            } catch {
                if Task.isCancelled || isCancellation(error) {
                    cancelled = true
                    break
                }
                let message = auth.message(for: error)
                if !auth.isLoggedIn || gen != generation || identity != currentIdentity {
                    cancelled = true
                    break
                }
                failureMessage = message
                // 继续尝试剩余页：部分页失败时其余页的数据仍可用于原地更新（但不删行）
            }
        }
        guard !cancelled, isCurrent(gen: gen, identity: identity) else {
            return WindowResult(result: .cancelled)
        }

        let outcome = list.applyWindowRefresh(requestedPages: pages, pages: fetched)
        syncSelection()
        switch outcome {
        case .authoritative(let vanished):
            self.error = nil
            let events = tracker.observe(list.items, stat: identity.stat)
            handle(events: events, haptic: true)
            return WindowResult(result: .ok, vanished: vanished, authoritative: true)
        case .partialFailure:
            // 部分页失败：列表原样保留（只做了原地更新），明确告知用户
            self.error = "部分分页刷新失败，已保留之前加载的列表" + (failureMessage.map { "：\($0)" } ?? "")
            let events = tracker.observe(list.items, stat: identity.stat, completeListing: false)
            handle(events: events, haptic: true)
            return WindowResult(result: .failed)
        }
    }

    /// 加载下一页：只向尾部追加/更新，不会丢掉已加载的分页
    private func loadMore() async {
        guard busy == .idle, auth.isLoggedIn else { return }
        let identity = LoadIdentity(stat: stat, session: sessionKey)
        guard identity == currentIdentity else { return }
        let next = list.loadedPages + 1
        guard list.loadedPages > 0, list.hasMore else { return }
        guard next <= PollPolicy.maxManualPages else {
            list.setHasMore(false)
            error = "最多加载 \(PollPolicy.maxManualPages) 页任务；可下拉刷新后重新加载。"
            return
        }
        operationID &+= 1
        let op = operationID
        let gen = generation
        busy = .more
        defer { if operationID == op { busy = .idle } }
        do {
            let items = try await auth.api.tasks(page: next, stat: identity.stat)
            guard isCurrent(gen: gen, identity: identity) else { return }
            guard list.applyMorePage(page: next, items: items) else { return }
            error = nil
            let events = tracker.observe(items, stat: identity.stat, completeListing: false)
            handle(events: events, haptic: true)
            syncSelection()
        } catch {
            guard isCurrent(gen: gen, identity: identity) else { return }
            self.error = auth.message(for: error)
        }
    }

    /// 任务从进行中列表消失后，用“已完成列表”验证是否真的完成（宁可不报，不误报）
    private func verifyCompletion(candidates: [String], gen: Int, identity: LoadIdentity) async {
        let pending = candidates.filter { tracker.wasKnownUnfinished($0) }
        guard !pending.isEmpty else { return }
        guard busy == .idle, isCurrent(gen: gen, identity: identity) else { return }
        operationID &+= 1
        let op = operationID
        busy = .refresh
        defer { if operationID == op { busy = .idle } }
        do {
            let completed = try await auth.api.tasks(page: 1, stat: 11)
            guard isCurrent(gen: gen, identity: identity) else { return }
            let events = tracker.observe(completed, stat: 11)
            handle(events: events, haptic: true)
        } catch {
            // 验证失败就不报，绝不凭“消失”推断完成
            _ = auth.message(for: error)
        }
    }

    // MARK: - 并发/代次守卫

    private func isCurrent(gen: Int, identity: LoadIdentity) -> Bool {
        !Task.isCancelled && gen == generation && identity == currentIdentity
    }

    private func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        return false
    }

    private func syncSelection() {
        selection.prune(valid: Set(list.items.map { $0.taskKey }))
    }

    private func toggleSelection(_ task: DirectTask) {
        let accepted = selection.toggle(task.taskKey)
        if !accepted {
            info = "一次最多选择 \(TaskSelection.limit) 个任务"
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }

    // MARK: - 批量 / 单条写操作

    private func runBatch(_ action: BatchAction) {
        guard busy == .idle, auth.isLoggedIn else { return }
        let identity = LoadIdentity(stat: stat, session: sessionKey)
        guard identity == currentIdentity else { return }
        let plan = BatchPlanner.plan(action: action, stat: stat, items: list.items,
                                     selectedKeys: Set(selection.keys))
        guard !plan.isEmpty else {
            info = "选中的任务不适用于「\(action.title)」，没有发送任何请求"
            return
        }
        Task { await executeBatch(action, plan: plan, identity: identity) }
    }

    private func act(_ task: DirectTask, _ action: BatchAction) {
        guard busy == .idle, auth.isLoggedIn else { return }
        let identity = LoadIdentity(stat: stat, session: sessionKey)
        guard identity == currentIdentity else { return }
        let target = BatchTarget(key: task.taskKey, actionTarget: task.taskActionTarget, name: task.name)
        let plan = BatchPlan(targets: BatchPlanner.isAllowed(action, stat: stat) ? [target] : [],
                             skipped: BatchPlanner.isAllowed(action, stat: stat) ? [] : [task.taskKey])
        guard !plan.isEmpty else {
            info = "当前列表不支持「\(action.title)」"
            return
        }
        Task { await executeBatch(action, plan: plan, identity: identity) }
    }

    /// 顺序执行批量写操作：一次一个请求，部分失败只汇总、不回滚、不自动重试；
    /// 失败的条目保留选中，成功的不保留。任何写操作只在用户明确点了按钮之后才发生。
    private func executeBatch(_ action: BatchAction, plan: BatchPlan, identity: LoadIdentity) async {
        guard busy == .idle, identity == currentIdentity, auth.isLoggedIn else { return }
        operationID &+= 1
        let op = operationID
        // 写操作期间作废在途读请求结果，避免旧数据回写
        generation &+= 1
        let gen = generation
        busy = .batch
        let targets = plan.targets
        var outcome = BatchOutcome()
        var aborted = false

        for (index, target) in targets.enumerated() {
            if Task.isCancelled || aborted || gen != generation || identity != currentIdentity {
                aborted = true
                outcome.aborted.append(contentsOf: targets[index...].map { $0.key })
                break
            }
            do {
                try await auth.api.taskAction(hash: target.actionTarget, action: action.apiAction)
                outcome.succeeded.append(target.key)
            } catch {
                if Task.isCancelled || gen != generation || identity != currentIdentity {
                    aborted = true
                    outcome.aborted.append(contentsOf: targets[index...].map { $0.key })
                    break
                }
                // 仍调用 auth.message(for:) 以触发会话失效时的自动登出，但绝不复用它的文案：
                // 服务端原始 message 可能包含链接/路径等敏感字段，界面只显示通用原因。
                _ = auth.message(for: error)
                if !auth.isLoggedIn || gen != generation || identity != currentIdentity {
                    // 登录态失效/变化：停止剩余请求
                    aborted = true
                    outcome.aborted.append(contentsOf: targets[index...].map { $0.key })
                    break
                }
                outcome.failed.append((key: target.key, message: safeFailureReason(error).text))
                // 单项失败不重试，继续处理剩余条目
            }
        }

        if operationID == op { busy = .idle }

        // 失败 + 被中止的条目保留选中，成功的移除
        selection.retain(outcome.failedKeys.union(Set(outcome.aborted)))

        if action == .delete && !outcome.succeeded.isEmpty {
            let removed = Set(outcome.succeeded)
            list.remove(keys: removed)
            tracker.forget(keys: removed)
            syncSelection()
        }
        info = outcome.summary(action: action)
        if outcome.hasFailures {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        } else if !outcome.succeeded.isEmpty {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        if aborted || !auth.isLoggedIn {
            error = "登录状态已变化，批量操作已停止"
            return
        }
        if gen == generation, identity == currentIdentity, !outcome.succeeded.isEmpty {
            // 写成功后刷新已加载窗口（用户主动触发的写操作，按整个已加载窗口刷新，最多 20 页）
            let pages = PollPolicy.pages(loadedPages: list.loadedPages, manual: true)
            let result = await windowRefresh(pages: pages, gen: generation, identity: identity)
            if result.authoritative {
                await verifyCompletion(candidates: result.vanished, gen: generation, identity: identity)
            }
        }
    }

    /// 把错误映射成不含服务端原文的通用原因
    private func safeFailureReason(_ error: Error) -> BatchFailureReason {
        if error is CancellationError { return .cancelled }
        if let apiError = error as? API115Error {
            switch apiError {
            case .sessionExpired: return .sessionExpired
            case .http: return .serverRejected
            case .message, .data: return .serverRejected
            }
        }
        if let urlError = error as? URLError {
            return urlError.code == .cancelled ? .cancelled : .network
        }
        return .unknown
    }

    // MARK: - 完成提示

    private func handle(events: [CompletionEvent], haptic: Bool) {
        guard !events.isEmpty else { return }
        if !timesLoaded {
            observedTimes = TaskCompletionStore.all(account: accountKey, fallbackAccounts: legacyAccountKeys)
            timesLoaded = true
        }
        let now = Date().timeIntervalSince1970
        let updated = ObservedCompletionPolicy.apply(events: events, existing: observedTimes, now: now)
        if updated != observedTimes {
            observedTimes = ObservedCompletionPolicy.pruned(updated)
            TaskCompletionStore.save(observedTimes, account: accountKey)
        }
        let text = CompletionBanner(events: events).text
        guard !text.isEmpty else { return }
        banner = text
        bannerToken &+= 1
        let token = bannerToken
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if token == bannerToken { banner = nil }
        }
        if haptic {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    /// 完成时间来自 115 的真实 finish_time（“完成于”），或本地首次观察到完成的时间（“发现完成于”）
    private func completionInfo(for task: DirectTask) -> TaskCompletionInfo? {
        let isFinished = stat == 11 || task.percent >= 100
        switch TaskCompletionDisplay.resolve(isFinished: isFinished,
                                             finishTime: task.finishTime,
                                             observedAt: observedTimes[task.taskStoreKey]) {
        case .none:
            return nil
        case .finishedAt(let date):
            return TaskCompletionInfo(date: date, isObserved: false)
        case .observedAt(let date):
            return TaskCompletionInfo(date: date, isObserved: true)
        }
    }

    // MARK: - 合并 key

    /// 合并用的稳定 key：优先 info hash，其次 id，最后退回文件名
    static func mergeKey(_ task: DirectTask) -> String {
        let hash = task.hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !hash.isEmpty { return "hash:" + hash }
        let id = task.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !id.isEmpty { return "id:" + id }
        return "name:" + task.name
    }

    private func addFromClipboard() {
        guard let text = UIPasteboard.general.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "剪贴板里没有链接"
            return
        }
        addRequest = AddTaskRequest(seed: text)
    }
}

/// 完成时间的来源：区分 115 返回的真实完成时间 与 本地首次观察到完成的时间
struct TaskCompletionInfo: Equatable {
    let date: Date
    /// true 表示 115 没有返回完成时间，这是本 App 首次看到它完成的时间（观察时间，不是真实完成时间）
    let isObserved: Bool
}

struct TaskRow: View {
    let task: DirectTask
    var completion: TaskCompletionInfo? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(task.name)
                .font(.subheadline)
                .lineLimit(2)

            ProgressView(value: min(max(task.percent, 0), 100), total: 100)
                .tint(task.percent >= 100 ? .green : .blue)

            HStack {
                Text(statusLine)
                    .font(.caption2)
                    .foregroundStyle(isCompleted ? Color.green : Color.secondary)

                Spacer()

                Text(ByteCountFormatter.string(fromByteCount: task.size, countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Text(String(format: "%.1f%%", task.percent))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Text(addTimeLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }

    private var isCompleted: Bool {
        task.percent >= 100 || completion != nil
    }

    /// 添加时间来自 115 的 add_time（解析失败为 0）。格式规则与完成时间一致。
    private var addTimeLine: String {
        guard task.addTime > 0 else { return "添加时间未知" }
        return "添加于 " + Self.format(Date(timeIntervalSince1970: TimeInterval(task.addTime)))
    }

    private var statusLine: String {
        if isCompleted {
            if let completion {
                let time = Self.format(completion.date)
                // 文案必须区分真实完成时间与本地观察时间，不能把观察时间伪装成 115 的完成时间
                return completion.isObserved ? "已完成 · 发现完成于 \(time)" : "已完成 · 完成于 \(time)"
            }
            return "已完成"
        }
        return statusText
    }

    private var statusText: String {
        switch task.status {
        case 3: return "下载失败"
        case 2: return "下载中"
        case 1: return "等待中"
        default: return task.percent > 0 ? "下载中" : "等待中"
        }
    }

    private static func format(_ date: Date) -> String {
        let cal = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        if cal.isDateInToday(date) {
            formatter.dateFormat = "HH:mm"
            return "今天 " + formatter.string(from: date)
        }
        if cal.component(.year, from: date) == cal.component(.year, from: Date()) {
            formatter.dateFormat = "MM-dd HH:mm"
        } else {
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
        }
        return formatter.string(from: date)
    }
}

/// 已完成任务的“首次观察到完成”时间记录（本地持久化，key -> epoch 秒）。
/// 按账号隔离存储：换账号不会拿到旧账号的观察值；旧版本的全局 key 只迁移一次。
enum TaskCompletionStore {
    private static let legacyDecoder = JSONDecoder()

    private static func decode(_ data: Data?) -> [String: Double]? {
        guard let data, let map = try? legacyDecoder.decode([String: Double].self, from: data) else { return nil }
        return map
    }

    private static func encode(_ map: [String: Double]) -> Data? {
        try? JSONEncoder().encode(map)
    }

    /// 当前账号的观察值（同账号关闭重开后仍可用）。
    /// - Parameter account: 账号摘要（SHA256 短摘要），只作为存储桶名，不含凭据原文
    /// - Parameter fallbackAccounts: 旧版桶名（如旧的 `uidSuffix` 桶），仅在当前账号桶为空时迁移一次
    static func all(account: String, fallbackAccounts: [String] = []) -> [String: Double] {
        let defaults = UserDefaults.standard
        let scopedKey = ObservedCompletionScope.storageKey(account: account)
        let scopedData = defaults.data(forKey: scopedKey)
        if let map = decode(scopedData) { return map }

        // 兼容早期 scoped 桶：把旧桶数据搬到摘要桶并清掉旧桶
        for fallback in fallbackAccounts where !fallback.isEmpty {
            let fallbackKey = ObservedCompletionScope.storageKey(account: fallback)
            guard fallbackKey != scopedKey, let old = decode(defaults.data(forKey: fallbackKey)) else { continue }
            let migrated = ObservedCompletionPolicy.pruned(old)
            save(migrated, account: account)
            defaults.removeObject(forKey: fallbackKey)
            return migrated
        }

        // 旧版本只有一个全局 key（不知道属于哪个账号）：只迁移一次给当时登录的账号
        let legacyExists = defaults.data(forKey: ObservedCompletionScope.legacyKey) != nil
        let alreadyMigrated = defaults.bool(forKey: ObservedCompletionScope.migratedFlagKey)
        if ObservedCompletionScope.shouldMigrateLegacy(account: account,
                                                       scopedExists: scopedData != nil,
                                                       legacyExists: legacyExists,
                                                       alreadyMigrated: alreadyMigrated),
           let legacy = decode(defaults.data(forKey: ObservedCompletionScope.legacyKey)) {
            let migrated = ObservedCompletionPolicy.pruned(legacy)
            save(migrated, account: account)
            defaults.set(true, forKey: ObservedCompletionScope.migratedFlagKey)
            defaults.removeObject(forKey: ObservedCompletionScope.legacyKey)
            return migrated
        }
        return [:]
    }

    static func save(_ map: [String: Double], account: String) {
        let key = ObservedCompletionScope.storageKey(account: account)
        if let data = encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func pruned(_ map: [String: Double]) -> [String: Double] {
        ObservedCompletionPolicy.pruned(map)
    }
}
