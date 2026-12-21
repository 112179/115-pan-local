import SwiftUI

struct AddTaskSheet: View {
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.dismiss) private var dismiss

    @State private var text: String
    // 记住上次选择的保存目录，下次打开默认使用它
    @AppStorage("addTask.folderID") private var folderID = "0"
    @AppStorage("addTask.folderName") private var folderName = "根目录"
    @State private var showPicker = false
    @State private var pickerStart: DirRoute?
    @ObservedObject private var favorites = FolderFavorites.shared
    @State private var busy = false
    @State private var message: String?
    @State private var error: String?

    init(seed: String = "") {
        _text = State(initialValue: seed)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 130)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.footnote, design: .monospaced))
                } header: {
                    Text("下载链接")
                } footer: {
                    Text("支持 magnet / ed2k / http / 115 分享链接，每行一个。")
                }

                Section("保存到") {
                    Button {
                        pickerStart = nil
                        showPicker = true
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
                }

                if !favorites.items.isEmpty {
                    Section {
                        ForEach(favorites.items) { fav in
                            Button {
                                pickerStart = DirRoute(id: fav.id, name: fav.name)
                                showPicker = true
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
                        }
                    } header: {
                        Text("收藏的文件夹")
                    } footer: {
                        Text("点按进入该文件夹，可在里面选它或它的子文件夹作为保存位置。")
                    }
                }

                if let message {
                    Section {
                        Label(message, systemImage: "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.green)
                    }
                }

                if let error {
                    Section {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("新建云下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("开始下载") { submit() }
                    }
                }
            }
            .sheet(isPresented: $showPicker, onDismiss: { pickerStart = nil }) {
                FolderPicker(start: pickerStart) { cid, name in
                    folderID = cid
                    folderName = name
                }
                .environmentObject(auth)
            }
        }
    }

    private func submit() {
        let urls = text
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == " " })
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard !urls.isEmpty else {
            error = "先粘贴至少一个链接"
            return
        }

        busy = true
        message = nil
        error = nil
        Task {
            do {
                // 先取 115 上已有的任务做查重：重复的（含输入里重复的）不再发给 115，只提交没有的
                let existing = await existingTaskKeys()
                var seen = Set<String>()
                var toSend: [String] = []
                var skipped = 0
                for url in urls {
                    let keys = DownloadLinkNormalizer.keys(for: url)
                    if !keys.isDisjoint(with: existing) || !keys.isDisjoint(with: seen) {
                        skipped += 1
                        continue
                    }
                    seen.formUnion(keys)
                    toSend.append(url)
                }
                guard !toSend.isEmpty else {
                    message = "共 \(skipped) 个重复链接，都已存在，未发送给 115"
                    text = ""
                    busy = false
                    return
                }
                var last = ""
                for url in toSend {
                    last = try await auth.api.addTask(url: url, cid: folderID)
                }
                message = skipped > 0 ? "\(last)（跳过 \(skipped) 个重复链接）" : last
                text = ""
            } catch {
                self.error = auth.message(for: error)
            }
            busy = false
        }
    }

    /// 拉取 115 已有任务（进行中 / 已完成 / 失败，最多各 10 页）的查重 key
    private func existingTaskKeys() async -> Set<String> {
        var keys = Set<String>()
        for stat in [12, 11, 9] {
            var page = 1
            while page <= 10 {
                guard let list = try? await auth.api.tasks(page: page, stat: stat) else { break }
                for task in list {
                    keys.formUnion(DownloadLinkNormalizer.keys(for: task))
                }
                if list.count < 50 { break }
                page += 1
            }
        }
        return keys
    }
}

/// 云下载链接查重：magnet / ed2k 取 info hash（统一成小写十六进制，32 位 base32 会解码成 40 位 hex），其它链接按小写 URL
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
        return ["url:" + lower]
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
    @State private var path: [DirRoute]

    /// start 不为空时直接进入该文件夹（用于从收藏列表点进来）
    init(start: DirRoute? = nil, onPick: @escaping (String, String) -> Void) {
        self.onPick = onPick
        _path = State(initialValue: start.map { [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            FolderLevel(cid: "0", name: "根目录", onPick: pick)
                .navigationTitle("选择文件夹")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: DirRoute.self) { route in
                    FolderLevel(cid: route.id, name: route.name, onPick: pick)
                        .navigationTitle(route.name)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { dismiss() }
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
