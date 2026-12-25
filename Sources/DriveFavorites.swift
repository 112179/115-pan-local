import Foundation
import Combine

/// 网盘收藏的一项（文件夹或文件）。只保存必要元数据，账号之间互相隔离存储。
struct DriveFavorite: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let isDir: Bool
    let size: Int64
    let pickcode: String
    let icon: String

    init(item: DirectFile) {
        self.id = item.id
        self.name = item.name
        self.isDir = item.isDir
        self.size = item.size
        self.pickcode = item.pickcode
        self.icon = item.icon
    }

    init(id: String, name: String, isDir: Bool, size: Int64, pickcode: String, icon: String) {
        self.id = id
        self.name = name
        self.isDir = isDir
        self.size = size
        self.pickcode = pickcode
        self.icon = icon
    }

    var directFile: DirectFile {
        DirectFile(id: id, name: name, isDir: isDir, size: size, pickcode: pickcode, icon: icon)
    }
}

/// 网盘收藏夹：按账号隔离持久化到 UserDefaults，只保存文件元数据（不保存 Cookie / 直链）。
@MainActor
final class DriveFavoritesStore: ObservableObject {
    static let shared = DriveFavoritesStore()

    @Published private(set) var items: [DriveFavorite] = []

    private let defaults = UserDefaults.standard
    private var account = ""

    private func storageKey(_ account: String) -> String {
        "drive.favorites.\(account)"
    }

    /// 切换/同步账号时读取对应账号的收藏列表
    func reload(account newAccount: String) {
        guard account != newAccount else { return }
        account = newAccount
        guard !newAccount.isEmpty,
              let data = defaults.data(forKey: storageKey(newAccount)),
              let decoded = try? JSONDecoder().decode([DriveFavorite].self, from: data) else {
            items = []
            return
        }
        items = decoded
    }

    func isFavorite(_ id: String) -> Bool {
        items.contains { $0.id == id }
    }

    func add(_ files: [DirectFile]) {
        guard !account.isEmpty else { return }
        var existing = Set(items.map(\.id))
        var changed = false
        for file in files where !file.id.isEmpty && !existing.contains(file.id) {
            items.append(DriveFavorite(item: file))
            existing.insert(file.id)
            changed = true
        }
        if items.count > 300 {
            items.removeFirst(items.count - 300)
            changed = true
        }
        if changed { persist() }
    }

    func remove(ids: Set<String>) {
        guard !account.isEmpty, !ids.isEmpty else { return }
        let before = items.count
        items.removeAll { ids.contains($0.id) }
        if items.count != before { persist() }
    }

    /// 选中的项目全部已收藏 → 取消收藏；否则收藏其中未收藏的项目
    func toggle(_ files: [DirectFile]) {
        guard !files.isEmpty else { return }
        if files.allSatisfy({ isFavorite($0.id) }) {
            remove(ids: Set(files.map(\.id)))
        } else {
            add(files)
        }
    }

    private func persist() {
        guard !account.isEmpty else { return }
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: storageKey(account))
        }
    }
}