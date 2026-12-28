import SwiftUI
import UIKit

// MARK: - 收藏网址模型与存储

struct WebFavorite: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var url: String
    var iconURL: String?

    init(id: UUID = UUID(), name: String, url: String, iconURL: String? = nil) {
        self.id = id
        self.name = name
        self.url = url
        self.iconURL = iconURL
    }
}

@MainActor
final class WebFavoritesStore: ObservableObject {
    static let shared = WebFavoritesStore()

    @Published private(set) var items: [WebFavorite] = []
    private let defaults = UserDefaults.standard
    private let storageKey = "webBrowser.favorites"

    private init() {
        if let data = defaults.data(forKey: storageKey),
           let list = try? JSONDecoder().decode([WebFavorite].self, from: data) {
            items = list
        }
    }

    func add(name: String, url: String, iconURL: String? = nil) {
        items.append(WebFavorite(name: name, url: url, iconURL: iconURL))
        persist()
    }

    func update(_ favorite: WebFavorite, name: String, url: String, iconURL: String? = nil) {
        guard let index = items.firstIndex(where: { $0.id == favorite.id }) else { return }
        items[index].name = name
        items[index].url = url
        items[index].iconURL = iconURL
        persist()
    }

    func remove(_ favorite: WebFavorite) {
        items.removeAll { $0.id == favorite.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - 手动去广告规则（按站点 host 保存）

@MainActor
final class WebAdRulesStore: ObservableObject {
    static let shared = WebAdRulesStore()

    private let defaults = UserDefaults.standard
    private let storageKey = "webBrowser.adRulesByHost"
    private var map: [String: [String]] = [:]

    private init() {
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            map = decoded
        }
    }

    private func normalize(_ host: String) -> String {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("www.") { return String(lower.dropFirst(4)) }
        return lower
    }

    func rules(for host: String) -> [String] {
        map[normalize(host)] ?? []
    }

    func add(_ selector: String, host: String) {
        guard !host.isEmpty, !selector.isEmpty else { return }
        let key = normalize(host)
        var list = map[key] ?? []
        guard !list.contains(selector) else { return }
        list.append(selector)
        if list.count > 80 { list.removeFirst(list.count - 80) }
        map[key] = list
        persist()
    }

    func clear(host: String) {
        guard !host.isEmpty else { return }
        map.removeValue(forKey: normalize(host))
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(map) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - 自动识别网站名称与图标

struct WebSiteMetadata: Sendable {
    var name: String?
    var iconURL: String?
}

enum WebSiteMetadataFetcher {
    private static let titleRegex = try? NSRegularExpression(pattern: "<title[^>]*>([\\s\\S]*?)</title>",
                                                             options: [.caseInsensitive])
    private static let whitespaceRegex = try? NSRegularExpression(pattern: "\\s+")
    private static let linkTagRegex = try? NSRegularExpression(pattern: "<link\\b[^>]*>",
                                                               options: [.caseInsensitive])
    private static let relAttrRegex = try? NSRegularExpression(pattern: "\\brel\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))",
                                                               options: [.caseInsensitive])
    private static let hrefAttrRegex = try? NSRegularExpression(pattern: "\\bhref\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))",
                                                                options: [.caseInsensitive])

    static func fetch(url: URL) async -> WebSiteMetadata {
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        request.setValue(API115.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else {
            return WebSiteMetadata()
        }
        let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        let base = response.url ?? url
        return parse(html: html, baseURL: base)
    }

    static func parse(html: String, baseURL: URL) -> WebSiteMetadata {
        let title = firstGroup(regex: titleRegex, in: html)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var name: String?
        if let title, !title.isEmpty {
            let collapsed: String
            if let ws = whitespaceRegex {
                let range = NSRange(location: 0, length: title.utf16.count)
                collapsed = ws.stringByReplacingMatches(in: title, options: [], range: range, withTemplate: " ")
            } else {
                collapsed = title
            }
            let cleaned = decodeEntities(collapsed)
            name = cleaned.count > 60 ? String(cleaned.prefix(60)) : cleaned
        }

        var iconCandidates: [(priority: Int, href: String)] = []
        let linkTags = allMatches(regex: linkTagRegex, in: html)
        for tag in linkTags {
            let rel = (attribute(regex: relAttrRegex, in: tag) ?? "").lowercased()
            guard rel.contains("icon") else { continue }
            guard let href = attribute(regex: hrefAttrRegex, in: tag), !href.isEmpty else { continue }
            let priority: Int
            if rel == "icon" || rel == "shortcut icon" {
                priority = 0
            } else if rel.contains("apple-touch-icon") {
                priority = 1
            } else {
                priority = 2
            }
            iconCandidates.append((priority, href))
        }
        var iconURLString: String?
        for candidate in iconCandidates.sorted(by: { $0.priority < $1.priority }) {
            let decoded = decodeEntities(candidate.href)
            if let resolved = URL(string: decoded, relativeTo: baseURL)?.absoluteURL,
               let scheme = resolved.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                iconURLString = resolved.absoluteString
                break
            }
        }
        return WebSiteMetadata(name: name, iconURL: iconURLString)
    }

    private static func firstGroup(regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex else { return nil }
        let range = NSRange(location: 0, length: text.utf16.count)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func allMatches(regex: NSRegularExpression?, in text: String) -> [String] {
        guard let regex else { return [] }
        let range = NSRange(location: 0, length: text.utf16.count)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    private static func attribute(regex: NSRegularExpression?, in tag: String) -> String? {
        guard let regex else { return nil }
        let range = NSRange(location: 0, length: tag.utf16.count)
        guard let match = regex.firstMatch(in: tag, options: [], range: range) else { return nil }
        for idx in 1..<match.numberOfRanges {
            if let r = Range(match.range(at: idx), in: tag) {
                return String(tag[r])
            }
        }
        return nil
    }

    private static func decodeEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}

// MARK: - 网站小图标

struct FaviconView: View {
    let urlString: String
    var iconURL: String? = nil

    private var resolvedFaviconURL: URL? {
        if let iconURL, !iconURL.isEmpty,
           let url = URL(string: iconURL),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url
        }
        var value = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.lowercased().hasPrefix("http://"), !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        guard let parsed = URL(string: value), let host = parsed.host, !host.isEmpty else { return nil }
        return URL(string: "https://\(host)/favicon.ico")
    }

    var body: some View {
        if let resolvedFaviconURL {
            AsyncImage(url: resolvedFaviconURL) { phase in
                if let image = phase.image {
                    image
                        .resizable()
                        .scaledToFit()
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                } else if phase.error != nil {
                    fallbackIcon
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        } else {
            fallbackIcon
        }
    }

    private var fallbackIcon: some View {
        Image(systemName: "globe")
            .font(.title3)
            .foregroundStyle(.secondary)
    }
}

// MARK: - 添加到收藏 / 编辑收藏（自动识别名称与图标）

struct FavoriteEditorView: View {
    let existing: WebFavorite?
    let suggested: WebFavorite?
    let onSave: (String, String, String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var url: String
    @State private var iconURL: String?
    @State private var error: String?
    @State private var detecting = false
    @State private var detectTask: Task<Void, Never>?
    @State private var lastAutoName = ""

    init(existing: WebFavorite?,
         suggested: WebFavorite? = nil,
         onSave: @escaping (String, String, String?) -> Void) {
        self.existing = existing
        self.suggested = suggested
        self.onSave = onSave
        let source = existing ?? suggested
        _name = State(initialValue: source?.name ?? "")
        _url = State(initialValue: source?.url ?? "https://")
        _iconURL = State(initialValue: source?.iconURL)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 12) {
                        FaviconView(urlString: url, iconURL: iconURL)
                            .frame(width: 42, height: 42)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name.isEmpty ? "网站名称" : name)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(detecting ? "正在自动识别网站名称和图标…"
                                 : (iconURL == nil ? "将使用站点默认图标" : "已自动识别网站图标"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section("名称") {
                    TextField("例如：115 首页", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("网址") {
                    TextField("https://example.com", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "添加收藏网址" : "编辑收藏网址")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        detectTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
            .onChange(of: url) { _, _ in
                scheduleDetect()
            }
            .onAppear {
                if existing == nil {
                    scheduleDetect()
                }
            }
            .onDisappear { detectTask?.cancel() }
        }
    }

    private static func normalizedURL(_ raw: String) -> URL? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != "https://", value != "http://" else { return nil }
        if !value.lowercased().hasPrefix("http://"), !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        guard let parsed = URL(string: value),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host, !host.isEmpty else { return nil }
        return parsed
    }

    private func scheduleDetect() {
        detectTask?.cancel()
        guard let parsed = Self.normalizedURL(url) else {
            detecting = false
            return
        }
        detecting = true
        detectTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled else { return }
            let meta = await WebSiteMetadataFetcher.fetch(url: parsed)
            guard !Task.isCancelled else { return }
            detecting = false
            if let title = meta.name, !title.isEmpty {
                let current = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if current.isEmpty || current == lastAutoName {
                    name = title
                    lastAutoName = title
                }
            }
            if let icon = meta.iconURL, !icon.isEmpty {
                iconURL = icon
            }
        }
    }

    private func save() {
        guard let parsed = Self.normalizedURL(url) else {
            error = "网址格式不正确"
            return
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = parsed.host ?? parsed.absoluteString
        onSave(trimmedName.isEmpty ? fallbackName : trimmedName,
               parsed.absoluteString,
               iconURL)
        dismiss()
    }
}

// MARK: - 再次点击底部「网页」标签的检测

extension Notification.Name {
    static let webBrowserTabReselected = Notification.Name("pan115.webBrowser.tabReselected")
}

/// 监听 UITabBar 的点击：在「网页」标签已经选中时再次点击它，发出通知唤醒顶部地址栏。
struct TabBarReselectWatcher: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> TabReselectWatcherController {
        TabReselectWatcherController()
    }

    func updateUIViewController(_ uiViewController: TabReselectWatcherController, context: Context) {}
}

@MainActor
final class TabReselectWatcherController: UIViewController, UIGestureRecognizerDelegate {
    private weak var observedTabBar: UITabBar?
    private weak var observedTabController: UITabBarController?
    private var tapRecognizer: UITapGestureRecognizer?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        attachIfNeeded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        attachIfNeeded()
    }

    private func findTabBarController() -> UITabBarController? {
        var current: UIViewController? = self
        while let vc = current {
            if let tab = vc as? UITabBarController { return tab }
            if let tab = vc.tabBarController { return tab }
            current = vc.parent
        }
        return nil
    }

    private func attachIfNeeded() {
        guard let tab = findTabBarController() else { return }
        if observedTabBar === tab.tabBar, tapRecognizer != nil {
            observedTabController = tab
            return
        }
        if let oldBar = observedTabBar, let oldTap = tapRecognizer {
            oldBar.removeGestureRecognizer(oldTap)
        }
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(handleTabBarTap))
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delegate = self
        tab.tabBar.addGestureRecognizer(recognizer)
        observedTabBar = tab.tabBar
        observedTabController = tab
        tapRecognizer = recognizer
    }

    @objc private func handleTabBarTap() {
        guard let tab = observedTabController, tab.selectedIndex == 3 else { return }
        NotificationCenter.default.post(name: .webBrowserTabReselected, object: nil)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}