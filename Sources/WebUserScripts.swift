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
    private var pendingPersistTask: Task<Void, Never>?
    private var isDirty = false
    private var lifecycleObservers: [NSObjectProtocol] = []

    private init() {
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) {
            map = decoded
        }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            UIApplication.willResignActiveNotification,
            UIApplication.willTerminateNotification,
        ]
        lifecycleObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.flush()
                }
            }
        }
    }

    func rawValues(for scriptID: UUID) -> [String: String] {
        map[scriptID.uuidString] ?? [:]
    }

    func set(scriptID: String, key: String, rawJSON: String) {
        guard !scriptID.isEmpty, !key.isEmpty else { return }
        map[scriptID, default: [:]][key] = rawJSON
        schedulePersist()
    }

    func remove(scriptID: String, key: String) {
        guard !scriptID.isEmpty, !key.isEmpty else { return }
        map[scriptID]?.removeValue(forKey: key)
        if map[scriptID]?.isEmpty == true { map.removeValue(forKey: scriptID) }
        schedulePersist()
    }

    func removeAll(scriptID: String) {
        guard !scriptID.isEmpty else { return }
        map.removeValue(forKey: scriptID)
        schedulePersist()
    }

    func flush() {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        guard isDirty else { return }
        isDirty = false
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func schedulePersist() {
        isDirty = true
        pendingPersistTask?.cancel()
        pendingPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            self?.flush()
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
    private final class RegexCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: NSRegularExpression] = [:]

        func regex(for pattern: String) -> NSRegularExpression? {
            lock.lock()
            if let cached = entries[pattern] {
                lock.unlock()
                return cached
            }
            lock.unlock()
            guard let compiled = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return nil
            }
            lock.lock()
            if entries.count > 256 { entries.removeAll(keepingCapacity: true) }
            entries[pattern] = compiled
            lock.unlock()
            return compiled
        }
    }

    private static let regexCache = RegexCache()

    private static func matchesRegex(_ pattern: String, in target: String) -> Bool {
        guard let regex = regexCache.regex(for: pattern) else { return false }
        let range = NSRange(location: 0, length: target.utf16.count)
        return regex.firstMatch(in: target, options: [], range: range) != nil
    }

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
            return matchesRegex(body, in: target)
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
        return matchesRegex(regex, in: target)
    }

    private static func wildcardRegex(_ value: String) -> String {
        value.split(separator: "*", omittingEmptySubsequences: false)
            .map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: ".*")
    }

    /// 把用户手动输入的网址或域名转成 Tampermonkey 风格的 @match 规则。
    /// 例如 `https://www.example.com/a/b` / `example.com` → `*://*.example.com/*`；
    /// 已经包含 `*://` 的规则原样接受。
    static func websitePattern(from raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains("*://") { return text }
        if text.hasPrefix("*") {
            let host = text.split(separator: "/").first.map(String.init) ?? text
            return "*://\(host)/*"
        }
        var value = text
        if !value.contains("://") { value = "https://" + value }
        if let url = URL(string: value), let host = url.host, !host.isEmpty {
            let lower = host.lowercased()
            let isIPLike = lower == "localhost" || lower.allSatisfy { $0.isNumber || $0 == "." || $0 == ":" }
            if isIPLike { return "*://\(lower)/*" }
            var base = lower
            if base.hasPrefix("www.") { base = String(base.dropFirst(4)) }
            return "*://*.\(base)/*"
        }
        if let hostPart = text.split(separator: "/").first.map(String.init), hostPart.contains(".") {
            let lower = hostPart.lowercased()
            var base = lower
            if base.hasPrefix("www.") { base = String(base.dropFirst(4)) }
            if base.hasPrefix("*.") { return "*://\(base)/*" }
            return "*://*.\(base)/*"
        }
        return nil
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
    private let builtinRevisionKey = "webBrowser.userScripts.builtinRevision"
    private static let builtinRevision = 13

    private init() {
        load()
        seedBuiltinIfNeeded()
        refreshBuiltinIfNeeded()
    }

    var hasBuiltinShub: Bool {
        scripts.contains { $0.builtin && $0.name.contains("SHub") }
    }

    private static var scriptsDirectoryURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Pan115Local/UserScripts", isDirectory: true)
    }

    private func scriptFileURL(for id: UUID) -> URL? {
        Self.scriptsDirectoryURL?.appendingPathComponent("\(id.uuidString).js")
    }

    private func readCodeFile(for id: UUID) -> String? {
        guard let url = scriptFileURL(for: id),
              let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func writeCodeFile(_ code: String, for id: UUID) {
        guard let dir = Self.scriptsDirectoryURL,
              let url = scriptFileURL(for: id),
              let data = code.data(using: .utf8) else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func deleteCodeFile(for id: UUID) {
        guard let url = scriptFileURL(for: id),
              FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              var list = try? JSONDecoder().decode([WebUserScript].self, from: data) else { return }
        var needsMigration = false
        for index in list.indices {
            if !list[index].code.isEmpty {
                // 旧版 UserDefaults 内联了脚本正文：加载后立刻迁移到分离存储
                needsMigration = true
            } else if let fileCode = readCodeFile(for: list[index].id) {
                list[index].code = fileCode
            } else if list[index].builtin {
                list[index].code = WebUserScriptsBuiltin.shubCode() ?? ""
            }
        }
        scripts = list
        if needsMigration {
            save()
        }
    }

    private func save(writeFiles: Bool = true) {
        let builtinCode = writeFiles ? WebUserScriptsBuiltin.shubCode() : nil
        var metadata: [WebUserScript] = []
        metadata.reserveCapacity(scripts.count)
        for script in scripts {
            if writeFiles {
                if script.builtin, let builtinCode, script.code == builtinCode {
                    deleteCodeFile(for: script.id)
                } else if !script.code.isEmpty {
                    writeCodeFile(script.code, for: script.id)
                } else {
                    deleteCodeFile(for: script.id)
                }
            }
            var entry = script
            entry.code = ""
            metadata.append(entry)
        }
        if let data = try? JSONEncoder().encode(metadata) {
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
        defaults.set(Self.builtinRevision, forKey: builtinRevisionKey)
    }

    /// 内置脚本升级（新增适配规则 / 移动端布局模块）时自动替换旧版内置脚本，
    /// 保留脚本 id（GM 数据）和用户的启用开关；升级过一次后不再覆盖用户之后的编辑。
    private func refreshBuiltinIfNeeded() {
        guard defaults.integer(forKey: builtinRevisionKey) < Self.builtinRevision else { return }
        guard let code = WebUserScriptsBuiltin.shubCode(),
              let parsed = UserScriptParser.parse(code, builtin: true) else { return }
        defaults.set(Self.builtinRevision, forKey: builtinRevisionKey)
        guard let index = scripts.firstIndex(where: { $0.builtin && $0.name.contains("SHub") }) else { return }
        var updated = parsed
        updated.id = scripts[index].id
        updated.enabled = scripts[index].enabled
        scripts[index] = updated
        save()
    }

    @discardableResult
    func restoreBuiltinShub() -> Bool {
        guard let code = WebUserScriptsBuiltin.shubCode(),
              var parsed = UserScriptParser.parse(code, builtin: true) else { return false }
        if let index = scripts.firstIndex(where: { $0.builtin && $0.name == parsed.name }) {
            parsed.id = scripts[index].id
            parsed.enabled = scripts[index].enabled
            scripts[index] = parsed
        } else {
            scripts.append(parsed)
        }
        save()
        return true
    }

    func update(_ script: WebUserScript) {
        guard let index = scripts.firstIndex(where: { $0.id == script.id }) else { return }
        scripts[index] = script
        save()
    }

    func addMatch(_ pattern: String, to script: WebUserScript) {
        guard let index = scripts.firstIndex(where: { $0.id == script.id }) else { return }
        guard !scripts[index].matches.contains(pattern) else { return }
        scripts[index].matches.append(pattern)
        save(writeFiles: false)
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
        save(writeFiles: false)
    }

    func remove(at offsets: IndexSet) {
        let removed = offsets.map { scripts[$0].id }
        scripts.remove(atOffsets: offsets)
        for id in removed {
            deleteCodeFile(for: id)
            WebUserScriptGMStore.shared.removeAll(scriptID: id.uuidString)
        }
        save(writeFiles: false)
    }

    func matchingScripts(for url: URL) -> [WebUserScript] {
        scripts.filter {
            $0.enabled && UserScriptMatcher.matches(url: url, patterns: $0.matches, excludes: $0.excludes)
        }
    }
}

// MARK: - 油猴脚本管理页

struct UserScriptManagerView: View {
    var currentPageURL: URL? = nil
    @ObservedObject private var store = WebUserScriptsStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var notice: String?
    @State private var showURLInstall = false
    @State private var editingScript: WebUserScript?

    var body: some View {
        NavigationStack {
            List {
                if let currentPageURL {
                    currentPageSection(for: currentPageURL)
                }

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
                    NavigationLink {
                        LogViewerView()
                    } label: {
                        Label("查看油猴注入日志", systemImage: "doc.text.magnifyingglass")
                    }
                } header: {
                    Text("安装")
                } footer: {
                    Text("脚本需要包含 // ==UserScript== 元数据（@name、@match）。支持基础 GM_getValue / GM_setValue / GM_deleteValue / GM_addStyle；GM 存储按脚本跨站点共享并持久化。")
                }
            }
            .sheet(item: $editingScript) { script in
                UserScriptEditorView(script: script, currentPageURL: currentPageURL)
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

    @ViewBuilder
    private func currentPageSection(for url: URL) -> some View {
        let host = url.host ?? url.absoluteString
        let matched = store.matchingScripts(for: url)
        let hostPattern = UserScriptMatcher.websitePattern(from: host)
        Section {
            LabeledContent("当前网站", value: host)
            if matched.isEmpty {
                Text("没有已启用的脚本匹配此网站，可在下面把它加入某个脚本：")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                if store.scripts.contains(where: { $0.enabled && $0.builtin }) {
                    Text("内置 SHub 脚本会在识别为 98堂/镜像论坛的页面自动运行（不依赖域名列表）；若当前页确实是镜像但脚本未出现，请手动加入该网站。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !store.scripts.isEmpty {
                    Menu {
                        ForEach(store.scripts) { script in
                            Button(script.name) {
                                if let hostPattern {
                                    store.addMatch(hostPattern, to: script)
                                    notice = "已把 \(host) 加入脚本「\(script.name)」，返回网页并刷新后生效"
                                }
                            }
                        }
                    } label: {
                        Label("手动把当前网站加入脚本", systemImage: "plus.circle")
                    }
                } else {
                    Text("还没有安装任何用户脚本")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("匹配脚本：\(matched.map { $0.name }.joined(separator: "、"))")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("当前网页")
        } footer: {
            Text("添加网站后请关闭本页，返回并刷新网页让脚本生效；也可以点脚本右侧的编辑按钮手动输入其它网址/域名。")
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
            Button {
                editingScript = script
            } label: {
                Image(systemName: "pencil.circle")
                    .font(.title3)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("编辑脚本")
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

// MARK: - 编辑脚本 / 手动添加网站

struct UserScriptEditorView: View {
    let script: WebUserScript
    var currentPageURL: URL? = nil

    @ObservedObject private var store = WebUserScriptsStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var version: String
    @State private var summary: String
    @State private var matches: [String]
    @State private var code: String
    @State private var showAddWebsite = false
    @State private var websiteInput = ""
    @State private var showCodeEditor = false
    @State private var saveError: String?

    init(script: WebUserScript, currentPageURL: URL? = nil) {
        self.script = script
        self.currentPageURL = currentPageURL
        _name = State(initialValue: script.name)
        _version = State(initialValue: script.version)
        _summary = State(initialValue: script.summary)
        _matches = State(initialValue: script.matches)
        _code = State(initialValue: script.code)
    }

    private var currentHost: String? {
        guard let currentPageURL else { return nil }
        if let host = currentPageURL.host, !host.isEmpty { return host }
        return currentPageURL.absoluteString
    }

    private var currentHostAlreadyMatched: Bool {
        guard let currentPageURL else { return true }
        return UserScriptMatcher.matches(url: currentPageURL, patterns: matches, excludes: [])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("名称", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("版本", text: $version)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("说明", text: $summary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    if matches.isEmpty {
                        Text("还没有生效网站，脚本不会运行")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    ForEach(matches, id: \.self) { pattern in
                        HStack(spacing: 8) {
                            Image(systemName: "globe")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(pattern)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer(minLength: 6)
                            Button(role: .destructive) {
                                matches.removeAll { $0 == pattern }
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("删除这条网站规则")
                        }
                    }
                    if let host = currentHost, !currentHostAlreadyMatched {
                        Button {
                            if let pattern = UserScriptMatcher.websitePattern(from: host) {
                                addPattern(pattern)
                            }
                        } label: {
                            Label("添加当前网站（\(host)）", systemImage: "plus.circle")
                        }
                    }
                    Button {
                        websiteInput = ""
                        showAddWebsite = true
                    } label: {
                        Label("手动输入网址 / 域名添加网站", systemImage: "plus.circle")
                    }
                } header: {
                    Text("生效网站（\(matches.count)）")
                } footer: {
                    Text("可直接输入网址、域名或 Tampermonkey 规则（如 example.com、https://example.com/path、*://*.example.com/*）；添加后该网站会匹配此脚本。")
                }

                Section {
                    Button {
                        showCodeEditor = true
                    } label: {
                        Label("编辑脚本代码", systemImage: "curlybraces")
                    }
                    Text("脚本代码 \(code.count) 字符")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("脚本")
                } footer: {
                    Text("内置脚本可点右上角「恢复内置」还原适配版本。")
                }

                if let saveError {
                    Section {
                        Text(saveError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(script.builtin ? "编辑内置脚本" : "编辑用户脚本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if script.builtin && script.name.contains("SHub") {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("恢复内置") {
                            store.restoreBuiltinShub()
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .alert("手动添加网站", isPresented: $showAddWebsite) {
                TextField("example.com 或 https://example.com/path", text: $websiteInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("添加") {
                    if let pattern = UserScriptMatcher.websitePattern(from: websiteInput) {
                        addPattern(pattern)
                        websiteInput = ""
                    } else {
                        saveError = "无法识别网址：请输入域名或 http(s) 网址"
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("支持输入域名、完整网址或 *://*.example.com/* 规则")
            }
            .sheet(isPresented: $showCodeEditor) {
                UserScriptCodeEditorView(code: $code)
            }
        }
    }

    private func addPattern(_ pattern: String) {
        guard !matches.contains(pattern) else { return }
        matches.append(pattern)
        saveError = nil
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            saveError = "脚本名称不能为空"
            return
        }
        var cleanedMatches: [String] = []
        for item in matches {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !cleanedMatches.contains(trimmed) { cleanedMatches.append(trimmed) }
        }
        guard !cleanedMatches.isEmpty else {
            saveError = "至少保留一条生效网站规则"
            return
        }
        var updated = script
        updated.name = trimmedName
        updated.version = version.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.matches = cleanedMatches
        updated.code = code
        store.update(updated)
        dismiss()
    }
}

struct UserScriptCodeEditorView: View {
    @Binding var code: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TextEditor(text: $code)
                .font(.system(.caption, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 6)
                .navigationTitle("编辑脚本代码")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}
