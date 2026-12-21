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

                Section {
                    Button {
                        submit()
                    } label: {
                        HStack {
                            Spacer()
                            if busy { ProgressView().padding(.trailing, 6) }
                            Text(busy ? "提交中…" : "开始下载").fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(busy)
                }
            }
            .navigationTitle("新建云下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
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
                var last = ""
                for url in urls {
                    last = try await auth.api.addTask(url: url, cid: folderID)
                }
                message = last
                text = ""
            } catch {
                self.error = auth.message(for: error)
            }
            busy = false
        }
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
