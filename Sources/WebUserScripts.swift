import SwiftUI
import UIKit
import Foundation

// MARK: - 用户脚本模型

struct WebUserScript: Codable, Identifiable {
    var id: UUID
    var name: String
    var namespace: String
    var version: String
    var summary: String
    var matches: [String]
    var excludes: [String]
    var runAt: String
    var code: String
    var enabled: Bool
    var builtin: Bool

    init(id: UUID = UUID(), name: String, namespace: String = "", version: String = "",
         summary: String = "", matches: [String], excludes: [String] = [],
         runAt: String = "document-end", code: String, enabled: Bool = true, builtin: Bool = false) {
        self.id = id
        self.name = name
        self.namespace = namespace
        self.version = version
        self.summary = summary
        self.matches = matches
        self.excludes = excludes
        self.runAt = runAt
        self.code = code
        self.enabled = enabled
        self.builtin = builtin
    }
}

enum UserScriptInstallError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}

/// GM_getValue/GM_setValue 的跨站点持久化存储（按脚本 UUID，值与油猴一样跨站点共享）。
@MainActor
final class WebUserScriptGMStore {
    static let shared = WebUserScriptGMStore()

    private let defaults = UserDefaults.standard
    private let storageKey = "webBrowser.userScriptGM"
    private var map: [String: [String: String]] = [:]

    private init() {
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            map = decoded
        }
    }

    func rawValues(for scriptID: UUID) -> [String: String] {
        map[scriptID.uuidString] ?? [:]
    }

    func set(scriptID: String, key: String, rawJSON: String) {
        guard !scriptID.isEmpty, !key.isEmpty else { return }
        map[scriptID, default: [:]][key] = rawJSON
        persist()
    }

    func remove(scriptID: String, key: String) {
        guard !scriptID.isEmpty, !key.isEmpty else { return }
        map[scriptID]?.removeValue(forKey: key)
        if map[scriptID]?.isEmpty == true { map.removeValue(forKey: scriptID) }
        persist()
    }

    func removeAll(scriptID: String) {
        guard !scriptID.isEmpty else { return }
        map.removeValue(forKey: scriptID)
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - 脚本元数据解析

enum UserScriptParser {
    static func parse(_ code: String, builtin: Bool = false) -> WebUserScript? {
        guard let start = code.range(of: "// ==UserScript=="),
              let end = code.range(of: "// ==/UserScript==", range: start.upperBound..<code.endIndex) else {
            return nil
        }
        let header = code[start.upperBound..<end.lowerBound]
        var values: [String: [String]] = [:]
        for rawLine in header.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("//") else { continue }
            var body = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            guard body.hasPrefix("@") else { continue }
            body.removeFirst()
            guard let split = body.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                values[body.lowercased(), default: []].append("")
                continue
            }
            let key = body[..<split].lowercased()
            let value = body[body.index(after: split)...].trimmingCharacters(in: .whitespaces)
            values[key, default: []].append(value)
        }
        let name = values["name"]?.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return nil }
        var matches = (values["match"] ?? []) + (values["include"] ?? [])
        matches = matches.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !matches.isEmpty else { return nil }
        var excludes = values["exclude"] ?? []
        excludes = excludes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let namespace = values["namespace"]?.first ?? ""
        let version = values["version"]?.first ?? ""
        let summary = values["description"]?.first ?? ""
        let runAt = values["run-at"]?.first ?? "document-end"
        return WebUserScript(name: name,
                             namespace: namespace,
                             version: version,
                             summary: summary,
                             matches: matches,
                             excludes: excludes,
                             runAt: runAt,
                             code: code,
                             enabled: true,
                             builtin: builtin)
    }
}

// MARK: - @match 匹配

enum UserScriptMatcher {
    static func matches(url: URL, patterns: [String], excludes: [String]) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return false }
        let target = url.absoluteString
        guard patterns.contains(where: { match(pattern: $0, target: target) }) else { return false }
        if excludes.contains(where: { match(pattern: $0, target: target) }) { return false }
        return true
    }

    static func match(pattern: String, target: String) -> Bool {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // /regex/ include 形式
        if trimmed.hasPrefix("/"), trimmed.hasSuffix("/"), trimmed.count > 2 {
            let body = String(trimmed.dropFirst().dropLast())
            return target.range(of: body, options: [.regularExpression, .caseInsensitive]) != nil
        }
        guard let schemeSep = trimmed.range(of: "://") else { return false }
        let schemePart = String(trimmed[..<schemeSep.lowerBound])
        let rest = String(trimmed[schemeSep.upperBound...])
        let hostPart: String
        let pathPart: String
        if let slash = rest.firstIndex(of: "/") {
            hostPart = String(rest[..<slash])
            pathPart = String(rest[slash...])
        } else {
            hostPart = rest
            pathPart = "/*"
        }
        guard !hostPart.isEmpty else { return false }

        let schemeRegex: String
        if schemePart == "*" {
            schemeRegex = "https?"
        } else {
            schemeRegex = NSRegularExpression.escapedPattern(for: schemePart)
        }

        let hostRegex: String
        if hostPart == "*" {
            hostRegex = "[^/]+"
        } else if hostPart.hasPrefix("*.") {
            let remainder = String(hostPart.dropFirst(2))
            hostRegex = "(?:[^/]+\\.)?" + wildcardRegex(remainder)
        } else {
            hostRegex = wildcardRegex(hostPart)
        }
        let pathRegex = wildcardRegex(pathPart)
        let regex = "^" + schemeRegex + "://" + hostRegex + pathRegex + "$"
        return target.range(of: regex, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func wildcardRegex(_ value: String) -> String {
        value.split(separator: "*", omittingEmptySubsequences: false)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: ".*")
    }
}

// MARK: - 脚本存储

@MainActor
final class WebUserScriptsStore: ObservableObject {
    static let shared = WebUserScriptsStore()

    @Published private(set) var scripts: [WebUserScript] = []
    private let defaults = UserDefaults.standard
    private let storageKey = "webBrowser.userScripts"
    private let seededKey = "webBrowser.userScripts.builtinShubSeeded"

    private init() {
        load()
        seedBuiltinIfNeeded()
    }

    var hasBuiltinShub: Bool {
        scripts.contains { $0.builtin && $0.name.contains("SHub") }
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let list = try? JSONDecoder().decode([WebUserScript].self, from: data) else { return }
        scripts = list
    }

    private func save() {
        if let data = try? JSONEncoder().encode(scripts) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func seedBuiltinIfNeeded() {
        guard !defaults.bool(forKey: seededKey) else { return }
        defaults.set(true, forKey: seededKey)
        guard let code = WebUserScriptsBuiltin.shubCode(),
              let parsed = UserScriptParser.parse(code, builtin: true) else {
            DebugLog.shared.log("userscript", "内置 SHub 脚本解析失败")
            return
        }
        if let index = scripts.firstIndex(where: { $0.builtin && $0.name == parsed.name }) {
            scripts[index] = parsed
        } else {
            scripts.append(parsed)
        }
        save()
    }

    @discardableResult
    func restoreBuiltinShub() -> Bool {
        guard let code = WebUserScriptsBuiltin.shubCode(),
              let parsed = UserScriptParser.parse(code, builtin: true) else { return false }
        if let index = scripts.firstIndex(where: { $0.builtin && $0.name == parsed.name }) {
            scripts[index] = parsed
        } else {
            scripts.append(parsed)
        }
        save()
        return true
    }

    @discardableResult
    func install(code: String, builtin: Bool = false) throws -> WebUserScript {
        guard let parsed = UserScriptParser.parse(code, builtin: builtin) else {
            throw UserScriptInstallError.invalid("不是有效的用户脚本：缺少 // ==UserScript== 元数据、@name 或 @match")
        }
        if let index = scripts.firstIndex(where: {
            $0.name == parsed.name && $0.namespace == parsed.namespace
        }) {
            var updated = parsed
            updated.id = scripts[index].id
            updated.enabled = true
            updated.builtin = scripts[index].builtin || builtin
            scripts[index] = updated
            save()
            return updated
        }
        scripts.append(parsed)
        save()
        return parsed
    }

    func setEnabled(_ script: WebUserScript, enabled: Bool) {
        guard let index = scripts.firstIndex(where: { $0.id == script.id }) else { return }
        scripts[index].enabled = enabled
        save()
    }

    func remove(at offsets: IndexSet) {
        let removed = offsets.map { scripts[$0].id.uuidString }
        scripts.remove(atOffsets: offsets)
        for id in removed { WebUserScriptGMStore.shared.removeAll(scriptID: id) }
        save()
    }

    func matchingScripts(for url: URL) -> [WebUserScript] {
        scripts.filter {
            $0.enabled && UserScriptMatcher.matches(url: url, patterns: $0.matches, excludes: $0.excludes)
        }
    }
}

// MARK: - 油猴脚本管理页

struct UserScriptManagerView: View {
    @ObservedObject private var store = WebUserScriptsStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var notice: String?
    @State private var showURLInstall = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if store.scripts.isEmpty {
                        Text("还没有安装用户脚本")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.scripts) { script in
                        row(script)
                    }
                    .onDelete { offsets in
                        store.remove(at: offsets)
                    }
                } header: {
                    Text("已安装（\(store.scripts.count)）")
                } footer: {
                    Text("启用的脚本会在匹配的网页加载完成后自动注入。内置「98堂-SHub增强面板」已适配 98堂及其镜像域名。左滑可删除，删除内置脚本后可在下方恢复。")
                }

                Section {
                    Button {
                        installFromClipboard()
                    } label: {
                        Label("从剪贴板导入用户脚本", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        showURLInstall = true
                    } label: {
                        Label("从网址安装用户脚本", systemImage: "link")
                    }
                    if !store.hasBuiltinShub {
                        Button {
                            if store.restoreBuiltinShub() {
                                notice = "已恢复内置 98堂-SHub 增强脚本"
                            } else {
                                notice = "恢复失败：内置脚本数据损坏"
                            }
                        } label: {
                            Label("恢复内置 98堂-SHub 增强脚本", systemImage: "arrow.clockwise")
                        }
                    }
                } header: {
                    Text("安装")
                } footer: {
                    Text("脚本需要包含 // ==UserScript== 元数据（@name、@match）。支持基础 GM_getValue / GM_setValue / GM_deleteValue / GM_addStyle；GM 存储按脚本跨站点共享并持久化。")
                }
            }
            .navigationTitle("油猴脚本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showURLInstall) {
                UserScriptURLInstallView(store: store)
            }
            .alert("油猴脚本", isPresented: Binding(get: { notice != nil },
                                                set: { if !$0 { notice = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(notice ?? "")
            }
        }
    }

    private func row(_ script: WebUserScript) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(script.name)
                        .font(.subheadline.weight(.medium))
                    if !script.version.isEmpty {
                        Text("v\(script.version)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if script.builtin {
                        Text("内置")
                            .font(.caption2)
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.blue.opacity(0.12), in: Capsule())
                    }
                }
                if !script.summary.isEmpty {
                    Text(script.summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text("匹配 \(script.matches.count) 条站点规则")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(get: { script.enabled },
                                     set: { store.setEnabled(script, enabled: $0) }))
                .labelsHidden()
        }
        .padding(.vertical, 2)
    }

    private func installFromClipboard() {
        let code = UIPasteboard.general.string ?? ""
        do {
            let script = try store.install(code: code)
            notice = "已安装：\(script.name) \(script.version)"
        } catch {
            notice = error.localizedDescription
        }
    }
}

struct UserScriptURLInstallView: View {
    @ObservedObject var store: WebUserScriptsStore
    @Environment(\.dismiss) private var dismiss
    @State private var urlText = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://example.com/script.user.js", text: $urlText)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("脚本地址")
                } footer: {
                    Text("地址需要直接返回 .user.js 文本（包含 // ==UserScript== 元数据）。")
                }
                Section {
                    Button {
                        install()
                    } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().controlSize(.small) }
                            Text(busy ? "正在下载…" : "下载并安装")
                        }
                    }
                    .disabled(busy || urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("从网址安装脚本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func install() {
        var value = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.lowercased().hasPrefix("http://"), !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        guard let url = URL(string: value), let host = url.host, !host.isEmpty else {
            error = "网址格式不正确"
            return
        }
        error = nil
        busy = true
        Task { @MainActor in
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 20
                request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
                    error = "下载失败：HTTP \(http.statusCode)"
                    busy = false
                    return
                }
                guard let code = String(data: data, encoding: .utf8), !code.isEmpty else {
                    error = "下载内容不是文本脚本"
                    busy = false
                    return
                }
                _ = try store.install(code: code)
                busy = false
                dismiss()
            } catch {
                self.error = "下载失败：\(error.localizedDescription)"
                busy = false
            }
        }
    }
}