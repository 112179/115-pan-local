import SwiftUI
import UIKit

struct TasksView: View {
    @EnvironmentObject private var auth: AuthStore

    @State private var tasks: [DirectTask] = []
    @State private var loading = false
    @State private var error: String?
    @State private var pendingDelete: DirectTask?
    @State private var showAdd = false
    @State private var seed = ""
    @State private var stat = 12
    @State private var page = 1
    @State private var hasMore = false
    @State private var loadingMore = false
    @State private var visible = false
    @State private var completedTimes: [String: Double] = [:]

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
            }

            if let error {
                Section {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if tasks.isEmpty && loading {
                Section {
                    HStack {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .padding(.vertical, 24)
                }
            } else if tasks.isEmpty && error == nil {
                Section {
                    Text(emptyText)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                ForEach(tasks) { task in
                    TaskRow(task: task, completedAt: completionTime(for: task))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            if stat == 11 {
                                Button {
                                    act(task, "restart")
                                } label: {
                                    Label("重下", systemImage: "arrow.clockwise")
                                }
                                .tint(.green)
                            } else if stat == 9 {
                                Button {
                                    act(task, "restart")
                                } label: {
                                    Label("重试", systemImage: "arrow.clockwise")
                                }
                                .tint(.green)
                            } else {
                                Button {
                                    act(task, "pause")
                                } label: {
                                    Label("暂停", systemImage: "pause.fill")
                                }
                                .tint(.orange)
                                Button {
                                    act(task, "resume")
                                } label: {
                                    Label("继续", systemImage: "play.fill")
                                }
                                .tint(.green)
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDelete = task
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                }
            }

            if hasMore && !tasks.isEmpty {
                Section {
                    Button {
                        Task { await load(reset: false) }
                    } label: {
                        HStack {
                            Spacer()
                            if loadingMore { ProgressView() } else { Text("加载更多") }
                            Spacer()
                        }
                    }
                    .disabled(loadingMore)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("任务")
        .refreshable { await load() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    seed = ""
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    addFromClipboard()
                } label: {
                    Image(systemName: "doc.on.clipboard")
                }
            }
        }
        .sheet(isPresented: $showAdd) {
            AddTaskSheet(seed: seed)
                .environmentObject(auth)
        }
        .confirmationDialog("删除这个任务？",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let task = pendingDelete { act(task, "del") }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(pendingDelete?.name ?? "")
        }
        .task(id: stat) {
            page = 1
            hasMore = false
            await load()
            await poll()
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
    }

    private var emptyText: String {
        switch stat {
        case 11: return "暂无已完成记录"
        case 9: return "暂无失败记录"
        default: return "暂无进行中的任务"
        }
    }

    private func load(reset: Bool = true) async {
        if reset {
            if tasks.isEmpty { loading = true }
        } else {
            guard !loadingMore else { return }
            loadingMore = true
        }
        do {
            let items = try await auth.api.tasks(page: reset ? 1 : page + 1, stat: stat)
            recordCompletionTimes(for: items)
            if reset {
                tasks = items
                page = 1
            } else {
                tasks += items
                page += 1
            }
            hasMore = items.count >= 50
            error = nil
        } catch {
            // 保留已加载的列表，只显示错误：轮询时网络瞬断不应该把列表清空
            self.error = auth.message(for: error)
        }
        loading = false
        loadingMore = false
    }

    private func poll() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if Task.isCancelled { break }
            guard UIApplication.shared.applicationState == .active, visible else { continue }
            await load()
        }
    }

    private func completionTime(for task: DirectTask) -> TimeInterval? {
        guard stat == 11 || task.percent >= 100 else { return nil }
        return completedTimes[task.storeKey]
    }

    /// 记录已完成任务的完成时间：优先用 115 返回的 finish_time，没有则记首次观察到完成的时间
    private func recordCompletionTimes(for items: [DirectTask]) {
        var times = completedTimes.isEmpty ? TaskCompletionStore.all() : completedTimes
        var dirty = false
        for task in items where stat == 11 || task.percent >= 100 {
            let key = task.storeKey
            if task.finishTime > 0 {
                if times[key] != Double(task.finishTime) {
                    times[key] = Double(task.finishTime)
                    dirty = true
                }
            } else if times[key] == nil {
                times[key] = Date().timeIntervalSince1970
                dirty = true
            }
        }
        if completedTimes.isEmpty || dirty {
            completedTimes = times
            if dirty { TaskCompletionStore.save(times) }
        }
    }

    private func act(_ task: DirectTask, _ action: String) {
        Task {
            do {
                try await auth.api.taskAction(hash: task.hash.isEmpty ? task.id : task.hash, action: action)
                await load()
            } catch {
                self.error = auth.message(for: error)
            }
        }
    }

    private func addFromClipboard() {
        guard let text = UIPasteboard.general.string,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "剪贴板里没有链接"
            return
        }
        seed = text
        showAdd = true
    }
}

struct TaskRow: View {
    let task: DirectTask
    var completedAt: TimeInterval? = nil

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
        }
        .padding(.vertical, 3)
    }

    private var isCompleted: Bool {
        task.percent >= 100 || completedAt != nil
    }

    private var statusLine: String {
        if isCompleted {
            if let completedAt {
                return "已完成 · \(Self.format(completedAt))"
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

    private static func format(_ ts: TimeInterval) -> String {
        let date = Date(timeIntervalSince1970: ts)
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

extension DirectTask {
    /// 本地持久化完成时间用的 key
    var storeKey: String {
        hash.isEmpty ? name : hash.lowercased()
    }
}

/// 已完成任务的完成时间记录（本地持久化，key -> epoch 秒）
enum TaskCompletionStore {
    private static let key = "tasks.completedTimes"

    static func all() -> [String: Double] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let map = try? JSONDecoder().decode([String: Double].self, from: data) else { return [:] }
        return map
    }

    static func save(_ map: [String: Double]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
