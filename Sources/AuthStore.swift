import Foundation
import Security
import CryptoKit

enum Keychain {
    private static let service = "com.minis.pan115local"

    static func save(_ value: String, key: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        // ThisDeviceOnly：登录态不进 iCloud 备份/迁移
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        if status != errSecSuccess { print("Keychain save failed: \(status)") }
    }

    static func read(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class AuthStore: ObservableObject {
    @Published private(set) var cookie: String

    /// 账号隔离键在 UserDefaults 里的键名；播放历史等本地数据用它做命名空间（见 `PlaybackHistoryStore`）
    static let accountKeyDefaultsKey = "auth.accountKey"

    init() {
        let saved = Keychain.read("cookie115") ?? ""
        // `_A1_` 是 web 分支的会话，直链接口会返回 errno 99；
        // 需要重新扫码；v1.8.8 起使用 115 原生 ios 分支登录，与使用 alipaymini 分支的 App 分端共存，避免互踢下线。
        if saved.contains("UID="), saved.contains("_A1_") {
            cookie = ""
            Keychain.delete("cookie115")
            UserDefaults.standard.set(true, forKey: "needsReloginHint")
        } else {
            cookie = saved
        }
        syncAccountKey()
    }

    /// 账号隔离键：UID 的 SHA-256 摘要（取前 16 字节十六进制）。
    /// 稳定（同一账号每次登录都相同）、不可逆、不含明文 UID / Cookie / 会话标识，可安全用作
    /// UserDefaults 键后缀。未登录返回空字符串。
    var accountKey: String {
        Self.accountKey(uid: api.userId)
    }

    /// 由 UID 派生账号隔离键（纯函数，便于测试）
    nonisolated static func accountKey(uid: String) -> String {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(("pan115local.account:" + trimmed).utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 把当前登录态的账号隔离键写进 UserDefaults（只写摘要，不写 Cookie 明文），
    /// 并让播放历史按新账号重新加载；退出登录时清掉该键，避免下一个账号看到上一位用户的历史。
    private func syncAccountKey() {
        let key = accountKey
        if key.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.accountKeyDefaultsKey)
        } else {
            UserDefaults.standard.set(key, forKey: Self.accountKeyDefaultsKey)
        }
        PlaybackHistoryStore.shared.reload()
    }

    var isLoggedIn: Bool { !cookie.isEmpty }

    var api: API115 { API115(cookie: cookie) }

    var accountName: String {
        let uid = api.userId
        return uid.isEmpty ? "已登录" : "UID \(uid)"
    }

    /// 只用于诊断，不泄露具体值
    var cookieKeys: String {
        cookie.split(separator: ";").compactMap { piece in
            piece.split(separator: "=", maxSplits: 1).first.map { String($0).trimmingCharacters(in: .whitespaces) }
        }.joined(separator: ",")
    }

    var uidSuffix: String {
        for piece in cookie.split(separator: ";") {
            let text = piece.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("UID="), let underscore = text.firstIndex(of: "_") {
                return String(text[underscore...])
            }
        }
        return "无"
    }

    func save(cookie: String) {
        self.cookie = cookie
        Keychain.save(cookie, key: "cookie115")
        DirectLinkCache.shared.clear()
        syncAccountKey()
    }

    /// 解析并规范化从另一个 App 复制来的 115 Cookie（UID/CID/SEID/KID）。
    /// 兼容带 "Cookie:" 前缀、换行、多余空白；拒绝 `_A1_` 网页会话（直链接口不可用）。
    nonisolated static func cleanedCookie(from raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.lowercased().hasPrefix("cookie:") {
            text = String(text.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let decoded = text.removingPercentEncoding, decoded.contains("UID=") {
            text = decoded
        }
        var pairs: [(String, String)] = []
        var dict: [String: String] = [:]
        for part in text.split(whereSeparator: { $0 == ";" || $0 == "\n" || $0 == "\r" }) {
            let pieces = part.split(separator: "=", maxSplits: 1).map {
                String($0).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard pieces.count == 2, !pieces[0].isEmpty else { continue }
            pairs.append((pieces[0], pieces[1]))
            dict[pieces[0]] = pieces[1]
        }
        let required = ["UID", "CID", "SEID", "KID"]
        guard required.allSatisfy({ !(dict[$0] ?? "").isEmpty }) else { return nil }
        guard let uid = dict["UID"], !uid.contains("_A1_") else { return nil }
        var ordered: [String] = []
        for key in required + pairs.map({ $0.0 }) where !ordered.contains(key) {
            ordered.append(key)
        }
        let pairMap = Dictionary(pairs, uniquingKeysWith: { _, new in new })
        return ordered.compactMap { key in pairMap[key].map { "\(key)=\($0)" } }.joined(separator: "; ")
    }

    /// 从剪贴板/文本导入登录信息；成功返回 true 并替换当前登录态
    @discardableResult
    func importCookie(_ raw: String) -> Bool {
        guard let cleaned = Self.cleanedCookie(from: raw) else { return false }
        save(cookie: cleaned)
        return true
    }

    func logout() {
        cookie = ""
        Keychain.delete("cookie115")
        DirectLinkCache.shared.clear()
        syncAccountKey()
    }

    /// 把错误转成用户可读文案；会话失效（errno 990001）时自动登出回到扫码页
    func message(for error: Error) -> String {
        if case API115Error.sessionExpired = error {
            logout()
            return "登录已失效，请重新扫码登录"
        }
        return error.localizedDescription
    }
}
