import SwiftUI
import UIKit

struct AddTaskSheet: View {
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.dismiss) private var dismiss

    @State private var text: String
    // 记住上次选择的保存目录，下次打开默认使用它
    @AppStorage("addTask.folderID") private var folderID = "0"
    @AppStorage("addTask.folderName") private var folderName = "根目录"
    @State private var pickerRequest: FolderPickerRequest?
    @ObservedObject private var favorites = FolderFavorites.shared
    @State private var busy = false
    @State private var cancelRequested = false
    @State private var message: String?
    @State private var error: String?
    @State private var quotaState: QuotaState = .loading
    @State private var quotaRequestID = 0

    private enum QuotaState: Equatable {
        case loading
        case loaded(CloudDownloadQuota)
        case failed(String)
    }

    /// 目录选择器的请求：item 驱动 sheet，连带起始目录一起打包，避免两个状态之间的时序问题
    private struct FolderPickerRequest: Identifiable {
        let id = UUID()
        let start: DirRoute?
    }

    init(seed: String = "") {
        _text = State(initialValue: seed)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("保存到") {
                    Button {
                        pickerRequest = FolderPickerRequest(start: nil)
                    } label: {
                        HStack {
                            Image(systemName: "folder.fill").foregroundStyle(.blue)
                            Text(folderName).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    // 提交期间锁定保存目录（提交开始时已记下当时的目录）
                    .disabled(busy)
                }

                if !favorites.items.isEmpty {
                    Section {
                        ForEach(favorites.items) { fav in
                            Button {
                                pickerRequest = FolderPickerRequest(start: DirRoute(id: fav.id, name: fav.name))
                            } label: {
                                HStack {
                                    Image(systemName: "star.fill").foregroundStyle(.yellow)
                                    Text(fav.name).foregroundStyle(.primary)
                                    Spacer()
                                    if fav.id == folderID {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.blue)
                                    }
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .disabled(busy)
                        }
                    } header: {
                        Text("收藏的文件夹")
                    } footer: {
                        Text("点按进入该文件夹，可在里面选它或它的子文件夹作为保存位置。")
                    }
                }

                quotaSection

                if let message {
                    Section {
                        Label {
                            Text(message).font(.footnote)
                        } icon: {
                            Image(systemName: busy ? "arrow.triangle.2.circlepath" : "checkmark.circle")
                        }
                        .foregroundStyle(busy ? Color.secondary : Color.green)
                    }
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 130)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.footnote, design: .monospaced))
                        // 提交期间不让改动输入，避免提交完回填剩余链接时把用户新输入覆盖掉
                        .disabled(busy)
                } header: {
                    Text("下载链接")
                } footer: {
                    Text("支持 magnet / ed2k / http / 115 分享链接，每行一个。提交完成后，没成功的链接会留在输入框里，改完可以再点开始下载重试。")
                }
            }
            .navigationTitle("新建云下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if busy {
                        // 提交过程中不直接关闭：先请求停止，没尝试的链接会留在输入框里
                        Button(cancelRequested ? "正在取消…" : "取消") { cancelRequested = true }
                            .disabled(cancelRequested)
                    } else {
                        Button("关闭") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("开始下载") { submit() }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        pasteFromClipboard()
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                    }
                    .disabled(busy)
                    .accessibilityLabel("粘贴剪贴板内容")
                }
            }
            .interactiveDismissDisabled(busy)
            .sheet(item: $pickerRequest) { request in
                FolderPicker(start: request.start) { cid, name in
                    folderID = cid
                    folderName = name
                }
                .environmentObject(auth)
            }
            .task { await loadQuota() }
        }
    }

    @ViewBuilder
    private var quotaSection: some View {
        Section {
            HStack(spacing: 8) {
                Image(systemName: "bolt.circle.fill")
                    .foregroundStyle(.orange)
                Text("剩余云下载次数")
                Spacer()
                switch quotaState {
                case .loading:
                    ProgressView()
                        .controlSize(.small)
                case .loaded(let quota):
                    Text("\(quota.remaining) 次")
                        .font(.body.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(quota.remaining > 0 ? Color.primary : Color.red)
                case .failed:
                    Button("重试") {
                        Task { await loadQuota() }
                    }
                    .font(.footnote)
                }
            }
        } footer: {
            if case .failed(let reason) = quotaState {
                Text("获取失败：\(reason)")
            }
        }
    }

    @MainActor
    private func loadQuota() async {
        quotaRequestID += 1
        let requestID = quotaRequestID
        guard auth.isLoggedIn else {
            quotaState = .failed("未登录")
            return
        }
        quotaState = .loading
        do {
            let quota = try await auth.api.cloudDownloadQuota()
            guard requestID == quotaRequestID else { return }
            quotaState = .loaded(quota)
        } catch {
            guard requestID == quotaRequestID else { return }
            if case API115Error.sessionExpired = error {
                auth.logout()
                return
            }
            quotaState = .failed(error.localizedDescription)
        }
    }

    /// 把剪贴板文本填进输入框：输入框为空时直接填入，已有内容时换行追加（不覆盖）。
    /// 系统自己会弹「允许粘贴」提示，这里不需要处理权限。
    @MainActor
    private func pasteFromClipboard() {
        guard !busy else { return }
        guard let clip = UIPasteboard.general.string?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !clip.isEmpty else {
            error = "剪贴板里没有可粘贴的内容"
            return
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            text = clip
        } else if text.hasSuffix("\n") {
            text += clip
        } else {
            text += "\n" + clip
        }
        error = nil
    }

    private func submit() {
        // busy 期间不再接受第二次提交（按钮已隐藏，这里再兜一道）
        guard !busy else { return }

        let urls = text
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !urls.isEmpty else {
            // 顺手清掉上一轮的成功提示，避免"成功 N 个"和新的红字同时留在界面上
            message = nil
            error = "先粘贴至少一个链接"
            return
        }

        // 提交开始时就把保存目录和登录会话拍下来：中途点选目录、换账号都不会影响这一批已发出的请求
        let cid = folderID
        let api = auth.api
        let startSession = currentSession()

        busy = true
        cancelRequested = false
        message = DownloadSubmissionProgress.checkingDuplicates.text
        error = nil

        let runtime = DownloadSubmissionRuntime(
            session: { self.currentSession() },
            isCancelled: { self.cancelRequested },
            onProgress: { progress in
                self.message = progress.text
            },
            fetchTasksPage: { [api] stat, page in try await api.tasks(page: page, stat: stat) },
            addTask: { url, cid in try await api.addTask(url: url, cid: cid) }
        )

        Task { @MainActor in
            // startSession 是点"开始下载"那一刻拍的快照，不会在这个 Task 真正开始执行时被重新拍成新账号
            let result = await DownloadSubmissionRunner.run(
                urls: urls,
                cid: cid,
                startSession: startSession,
                runtime: runtime
            )

            busy = false
            cancelRequested = false
            // 成功和确认重复的移出输入框；失败和没尝试的原样留下，可以直接再点"开始下载"重试
            text = result.remainingLinks.joined(separator: "\n")

            let summary = result.displayText()
            if result.isCleanSuccess {
                message = summary
                error = nil
            } else {
                message = nil
                error = summary
            }

            // 登录失效沿用原来的处理：登出并回到扫码页。
            // 但只在登录会话还是提交开始时那一个时才登出——旧会话报的 990001 不能把中途新登录的账号登出。
            if DownloadSubmissionRunner.shouldLogout(after: result.stop, start: startSession, current: currentSession()) {
                auth.logout()
            } else {
                // 提交可能消耗了云下载次数，重新查询剩余次数
                await loadQuota()
            }
        }
    }

    /// 当前登录会话快照；只用来发现提交中途会话失效 / 切换，不展示也不记录
    private func currentSession() -> DownloadSubmissionSession {
        guard auth.isLoggedIn else {
            return DownloadSubmissionSession(isLoggedIn: false, fingerprint: "none")
        }
        return DownloadSubmissionSession(isLoggedIn: true, fingerprint: String(auth.cookie.hashValue))
    }
}

/// 云下载链接查重：magnet / ed2k 取 info hash（统一成小写十六进制，32 位 base32 会解码成 40 位 hex），
/// 其它链接按"scheme + host 小写、path/query 原样"的 URL 比较（绝不改动要发给 115 的原文）
enum DownloadLinkNormalizer {
    static func keys(for link: String) -> Set<String> {
        let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("magnet:"), let raw = magnetHash(trimmed) {
            return Set(hashVariants(raw).map { "hash:" + $0 })
        }
        if lower.hasPrefix("ed2k://"), let raw = ed2kHash(trimmed) {
            return Set(hashVariants(raw).map { "hash:" + $0 })
        }
        return ["url:" + urlIdentity(trimmed)]
    }

    /// 普通链接的查重标识：只把 scheme 和 host 统一成小写（这两部分大小写不敏感），
    /// path / query / fragment 保持原样——它们区分大小写，整条 URL 小写会把不同链接误判成重复。
    /// 解析不出来的链接原样比较，宁可漏判也不误判。
    static func urlIdentity(_ link: String) -> String {
        guard let comps = URLComponents(string: link),
              let scheme = comps.scheme, !scheme.isEmpty,
              let host = comps.host, !host.isEmpty else {
            return link
        }
        var normalized = comps
        normalized.scheme = scheme.lowercased()
        let loweredHost = host.lowercased()
        normalized.host = loweredHost
        guard let rebuilt = normalized.string, !rebuilt.isEmpty, normalized.host == loweredHost else {
            return link
        }
        return rebuilt
    }

    static func keys(for task: DirectTask) -> Set<String> {
        let h = task.hash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !h.isEmpty else { return [] }
        return Set(hashVariants(h).map { "hash:" + $0 })
    }

    private static func magnetHash(_ link: String) -> String? {
        guard let range = link.range(of: "xt=urn:btih:", options: [.caseInsensitive]) else { return nil }
        let rest = link[range.upperBound...]
        let token = rest.prefix { $0 != "&" && $0 != " " && $0 != "\n" }
        let hash = String(token).trimmingCharacters(in: .whitespacesAndNewlines)
        return hash.count >= 32 ? hash : nil
    }

    private static func ed2kHash(_ link: String) -> String? {
        // ed2k://|file|名字|大小|HASH|/
        let parts = link.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 5 else { return nil }
        let hash = parts[4].trimmingCharacters(in: .whitespacesAndNewlines)
        return hash.isEmpty ? nil : hash
    }

    private static func hashVariants(_ raw: String) -> Set<String> {
        let s = raw.lowercased()
        var out: Set<String> = [s]
        if s.count == 32, let hex = base32ToHex(s) {
            out.insert(hex)
        }
        return out
    }

    /// base32（BT info hash 常用 32 位写法）→ 40 位小写十六进制；不是合法 base32 或长度不对返回 nil
    private static func base32ToHex(_ s: String) -> String? {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var buffer: UInt64 = 0
        var bits = 0
        var bytes: [UInt8] = []
        for ch in s {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            buffer = (buffer << 5) | UInt64(idx)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> UInt64(bits)) & 0xFF))
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

struct FavoriteFolder: Codable, Identifiable, Equatable {
    let id: String
    let name: String
}

/// 云下载保存位置的收藏夹（持久化到 UserDefaults）
final class FolderFavorites: ObservableObject, @unchecked Sendable {
    static let shared = FolderFavorites()
    private static let storageKey = "addTask.favoriteFolders"

    @Published private(set) var items: [FavoriteFolder] = []

    init() {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
              let list = try? JSONDecoder().decode([FavoriteFolder].self, from: data) else { return }
        items = list
    }

    func isFavorite(_ id: String) -> Bool {
        items.contains { $0.id == id }
    }

    func toggle(id: String, name: String) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            items.remove(at: index)
        } else {
            items.append(FavoriteFolder(id: id, name: name))
        }
        persist()
    }

    func remove(_ id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

struct FolderPicker: View {
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.dismiss) private var dismiss

    let onPick: (String, String) -> Void
    @State private var root: DirRoute
    @State private var path: [DirRoute] = []

    private static let rootRoute = DirRoute(id: "0", name: "根目录")

    /// start 不为空时把该文件夹当作导航根（用于从收藏列表点进来，直接看到它的子文件夹和「保存到它」）
    init(start: DirRoute? = nil, onPick: @escaping (String, String) -> Void) {
        self.onPick = onPick
        _root = State(initialValue: start ?? Self.rootRoute)
    }

    var body: some View {
        NavigationStack(path: $path) {
            FolderLevel(cid: root.id, name: root.name, onPick: pick)
                .id(root.id)   // root 切换时重建层级状态与加载
                .navigationTitle(root.id == "0" ? "选择文件夹" : root.name)
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: DirRoute.self) { route in
                    FolderLevel(cid: route.id, name: route.name, onPick: pick)
                        .navigationTitle(route.name)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
                    }
                    if root.id != "0" {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("根目录") {
                                path.removeAll()
                                root = Self.rootRoute
                            }
                        }
                    }
                }
        }
    }

    private func pick(_ cid: String, _ name: String) {
        onPick(cid, name)
        dismiss()
    }
}

struct FolderLevel: View {
    @EnvironmentObject private var auth: AuthStore

    let cid: String
    let name: String
    let onPick: (String, String) -> Void
    @ObservedObject var favorites = FolderFavorites.shared

    @State private var folders: [DirectFile] = []
    @State private var loading = false
    @State private var error: String?
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var creating = false

    var body: some View {
        List {
            Section {
                Button {
                    onPick(cid, name)
                } label: {
                    Label("保存到「\(name)」", systemImage: "checkmark.circle")
                }
                if cid != "0" {
                    Button {
                        favorites.toggle(id: cid, name: name)
                    } label: {
                        Label(favorites.isFavorite(cid) ? "已收藏此文件夹（点按取消）" : "收藏此文件夹",
                              systemImage: favorites.isFavorite(cid) ? "star.fill" : "star")
                            .foregroundStyle(favorites.isFavorite(cid) ? Color.yellow : Color.primary)
                    }
                }
            }

            if !favorites.items.isEmpty {
                Section("收藏的文件夹") {
                    ForEach(favorites.items) { fav in
                        NavigationLink(value: DirRoute(id: fav.id, name: fav.name)) {
                            HStack {
                                Image(systemName: "star.fill").foregroundStyle(.yellow)
                                Text(fav.name).foregroundStyle(.primary)
                                Spacer()
                                if fav.id == cid {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.blue)
                                }
                            }
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                favorites.remove(fav.id)
                            } label: {
                                Label("取消收藏", systemImage: "star.slash")
                            }
                        }
                    }
                }
            }

            Section {
                Button {
                    newFolderName = ""
                    showNewFolder = true
                } label: {
                    HStack {
                        Label("新建文件夹", systemImage: "folder.badge.plus")
                        if creating {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(creating)
            }

            Section {
                if loading && folders.isEmpty {
                    HStack {
                        ProgressView()
                        Text("读取中…").foregroundStyle(.secondary)
                    }
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
                ForEach(folders) { folder in
                    NavigationLink(value: DirRoute(id: folder.id, name: folder.name)) {
                        HStack(spacing: 8) {
                            FolderRow(name: folder.name)
                            Spacer(minLength: 0)
                            if favorites.isFavorite(folder.id) {
                                Image(systemName: "star.fill")
                                    .font(.footnote)
                                    .foregroundStyle(.yellow)
                            }
                        }
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if favorites.isFavorite(folder.id) {
                            Button {
                                favorites.remove(folder.id)
                            } label: {
                                Label("取消收藏", systemImage: "star.slash")
                            }
                            .tint(.gray)
                        } else {
                            Button {
                                favorites.toggle(id: folder.id, name: folder.name)
                            } label: {
                                Label("收藏", systemImage: "star")
                            }
                            .tint(.yellow)
                        }
                    }
                }
                if !loading && folders.isEmpty && error == nil {
                    Text("没有子文件夹").foregroundStyle(.secondary)
                }
            } header: {
                Text("子文件夹")
            }
        }
        .task { await load() }
        .alert("新建文件夹", isPresented: $showNewFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("创建") { createFolder() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("在「\(name)」下创建")
        }
    }

    private func createFolder() {
        let trimmed = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        creating = true
        Task {
            do {
                try await auth.api.mkdir(name: trimmed, pid: cid)
                try? await Task.sleep(nanoseconds: 500_000_000)
                await load()
                error = nil
            } catch {
                self.error = auth.message(for: error)
            }
            creating = false
        }
    }

    private func load() async {
        loading = true
        do {
            let result = try await auth.api.files(cid: cid, limit: 1000)
            folders = result.items.filter { $0.isDir }
            error = nil
        } catch {
            self.error = auth.message(for: error)
        }
        loading = false
    }
}
