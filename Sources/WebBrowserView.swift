import SwiftUI
import WebKit
import UIKit

// MARK: - 收藏网址模型与存储

struct WebFavorite: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var url: String

    init(id: UUID = UUID(), name: String, url: String) {
        self.id = id
        self.name = name
        self.url = url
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

    func add(name: String, url: String) {
        items.append(WebFavorite(name: name, url: url))
        persist()
    }

    func update(_ favorite: WebFavorite, name: String, url: String) {
        guard let index = items.firstIndex(where: { $0.id == favorite.id }) else { return }
        items[index].name = name
        items[index].url = url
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

// MARK: - 浏览器模型

@MainActor
final class WebBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var address: String = ""
    @Published var title: String = ""
    @Published var currentURL: URL?
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var errorMessage: String?
    @Published var isHome = true
    /// 页面里识别出的 115 分享 / 磁力 / ed2k 链接（去重）
    @Published var detectedLinks: [String] = []
    /// 点击页面里的磁力 / ed2k 链接时，先拦下来交给「新建云下载」
    @Published var pendingLinkToAdd: String?

    /// 地址栏正在输入时，不让页面跳转回写地址，避免打断输入
    var addressEditing = false

    let webView: WKWebView
    private var progressObservation: NSKeyValueObservation?
    private var pageGeneration = 0

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: config)
        self.webView = webView
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = API115.userAgent
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            let value = Double(webView.estimatedProgress)
            Task { @MainActor [weak self] in
                self?.progress = max(0, min(1, value))
            }
        }
    }

    // MARK: 地址解析 / 导航

    /// 输入网址或搜索词：http(s) 链接或带点的域名直接打开，其余用百度搜索
    private static func resolvedURL(from raw: String) -> URL? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let candidate = URL(string: text),
           let scheme = candidate.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return candidate
        }
        if text.contains("."), !text.contains(" ") {
            return URL(string: "https://" + text)
        }
        var comps = URLComponents(string: "https://www.baidu.com/s")!
        comps.queryItems = [URLQueryItem(name: "wd", value: text)]
        return comps.url
    }

    func openInput(_ input: String) {
        guard let url = Self.resolvedURL(from: input) else {
            errorMessage = "网址无效"
            return
        }
        address = url.absoluteString
        addressEditing = false
        errorMessage = nil
        detectedLinks = []
        isHome = false
        webView.load(URLRequest(url: url))
    }

    func submitAddress() {
        openInput(address)
    }

    func goHome() {
        webView.stopLoading()
        isLoading = false
        errorMessage = nil
        detectedLinks = []
        addressEditing = false
        isHome = true
    }

    func goBack() {
        guard webView.canGoBack else { return }
        webView.goBack()
    }

    func goForward() {
        guard webView.canGoForward else { return }
        webView.goForward()
    }

    func reload() {
        if webView.url != nil {
            errorMessage = nil
            webView.reload()
        } else if !address.isEmpty {
            openInput(address)
        }
    }

    func stopLoading() {
        webView.stopLoading()
        isLoading = false
    }

    func refreshDetectedLinks() {
        guard !isHome else { return }
        detectLinks()
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        pageGeneration += 1
        isLoading = true
        errorMessage = nil
        detectedLinks = []
        updateNavigationState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        updateNavigationState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        progress = 1
        updateNavigationState()
        syncAddressAndTitle()
        detectLinks()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFailure(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isLoading = false
        errorMessage = "网页进程已结束，点「重试」重新加载"
    }

    // 支持 target="_blank" 的链接在当前 WebView 内打开
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    /// 点页面里的磁力 / ed2k 链接时不要交给系统，直接交给「新建云下载」
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url {
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "magnet" || scheme == "ed2k" {
                pendingLinkToAdd = url.absoluteString
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    private func handleFailure(_ error: Error) {
        let nsError = error as NSError
        // 用户主动停止/跳转时的 NSURLErrorCancelled 不当作错误显示
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        isLoading = false
        errorMessage = nsError.localizedDescription
        updateNavigationState()
    }

    private func updateNavigationState() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        currentURL = webView.url
    }

    private func syncAddressAndTitle() {
        if let url = webView.url {
            currentURL = url
            if !addressEditing { address = url.absoluteString }
        }
        title = webView.title ?? ""
    }

    // MARK: - 页面链接识别（115 分享 / magnet / ed2k）

    private static let detectLinksScript = #"""
    (function() {
      const out = [];
      const seen = {};
      const add = (u) => {
        if (!u) return;
        u = String(u).trim();
        if (!u || seen[u]) return;
        if (/^magnet:/i.test(u) || /^ed2k:\/\//i.test(u) ||
            /^https?:\/\/(?:[a-z0-9-]+\.)*(?:115|115cdn|anxia)\.com\/s\//i.test(u)) {
          seen[u] = 1;
          out.push(u);
        }
      };
      try {
        document.querySelectorAll('a[href]').forEach(function(a) {
          add(a.href || a.getAttribute('href') || '');
        });
        const text = document.body ? (document.body.innerText || '') : '';
        const re = /(magnet:\?[^\s"'<>]+|ed2k:\/\/\|[^\s"'<>]+|https?:\/\/(?:[a-z0-9-]+\.)*(?:115|115cdn|anxia)\.com\/s\/[^\s"'<>]+)/gi;
        let m;
        while ((m = re.exec(text)) !== null) add(m[1]);
      } catch (e) {}
      return JSON.stringify(out.slice(0, 200));
    })();
    """#

    private func detectLinks() {
        let gen = pageGeneration
        let webView = self.webView
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scanLinks(webView: webView, generation: gen)
            // 有些站点的链接是稍后动态插入的，再扫一次
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, self.pageGeneration == gen, !self.isHome else { return }
            await self.scanLinks(webView: webView, generation: gen)
        }
    }

    private func scanLinks(webView: WKWebView, generation: Int) async {
        guard !isHome, pageGeneration == generation else { return }
        do {
            let result = try await webView.evaluateJavaScript(Self.detectLinksScript)
            guard pageGeneration == generation, !isHome else { return }
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let list = try? JSONSerialization.jsonObject(with: data) as? [String] else { return }
            detectedLinks = list
        } catch {
            // 页面不支持脚本 / 加载失败时忽略识别错误
        }
    }
}

// MARK: - 页面视图

private struct WebViewContainer: UIViewRepresentable {
    let model: WebBrowserModel

    func makeUIView(context: Context) -> WKWebView {
        model.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct WebBrowserView: View {
    @StateObject private var model = WebBrowserModel()
    @ObservedObject private var favorites = WebFavoritesStore.shared
    @FocusState private var addressFocused: Bool
    @State private var homeQuery = ""
    @State private var favoriteEditor: FavoriteEditorRequest?

    private struct FavoriteEditorRequest: Identifiable {
        let id = UUID()
        let existing: WebFavorite?
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.isHome {
                addressBar
                if model.isLoading {
                    ProgressView(value: model.progress)
                        .progressViewStyle(.linear)
                        .tint(.accentColor)
                }
            }
            ZStack {
                WebViewContainer(model: model)
                if model.isHome {
                    homeView
                } else {
                    if let error = model.errorMessage {
                        VStack(spacing: 10) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 34))
                                .foregroundStyle(.secondary)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button("重试") { model.reload() }
                                .buttonStyle(.bordered)
                        }
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .padding(24)
                    }
                    detectedLinksOverlay
                }
            }
        }
        .background(Color(.systemBackground))
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: addressFocused) { _, focused in
            model.addressEditing = focused
        }
        .onChange(of: model.pendingLinkToAdd) { _, link in
            guard let link, !link.isEmpty else { return }
            model.pendingLinkToAdd = nil
            DeepLinkRouter.shared.submit(seed: link)
        }
        .sheet(item: $favoriteEditor) { request in
            FavoriteEditorView(existing: request.existing) { name, url in
                if let existing = request.existing {
                    favorites.update(existing, name: name, url: url)
                } else {
                    favorites.add(name: name, url: url)
                }
            }
        }
    }

    // MARK: 首页（搜索栏 + 收藏网址）

    private var homeView: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 6) {
                    Image(systemName: "safari")
                        .font(.system(size: 34))
                        .foregroundStyle(.blue)
                    Text("网页")
                        .font(.title2.bold())
                    Text("搜索网页，或点击收藏的网址")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 28)

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("搜索或输入网址", text: $homeQuery)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.search)
                        .onSubmit { searchFromHome() }
                    if !homeQuery.isEmpty {
                        Button {
                            homeQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                    Button("搜索") { searchFromHome() }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderless)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                        .disabled(homeQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, 14)
                .frame(height: 46)
                .background(Color(.secondarySystemBackground), in: Capsule())

                VStack(alignment: .leading, spacing: 10) {
                    Text("收藏网址")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if favorites.items.isEmpty {
                        Text("还没有收藏网址，点下面「+ 添加」保存常用网站")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, 6)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 14)],
                              spacing: 18) {
                        ForEach(favorites.items) { favorite in
                            favoriteTile(favorite)
                        }
                        addFavoriteTile
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 18)
            .padding(.bottom, 24)
        }
        .background(Color(.systemBackground))
    }

    private func searchFromHome() {
        let text = homeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        homeQuery = ""
        model.openInput(text)
    }

    private func favoriteTile(_ favorite: WebFavorite) -> some View {
        Button {
            model.openInput(favorite.url)
        } label: {
            VStack(spacing: 7) {
                FaviconView(urlString: favorite.url)
                    .frame(width: 52, height: 52)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 13))
                Text(favorite.name.isEmpty ? favorite.url : favorite.name)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: 80)
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                favoriteEditor = FavoriteEditorRequest(existing: favorite)
            } label: {
                Label("编辑", systemImage: "pencil")
            }
            Button(role: .destructive) {
                favorites.remove(favorite)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private var addFavoriteTile: some View {
        Button {
            favoriteEditor = FavoriteEditorRequest(existing: nil)
        } label: {
            VStack(spacing: 7) {
                Image(systemName: "plus")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.blue)
                    .frame(width: 52, height: 52)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 13))
                Text("添加")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: 地址栏与识别结果

    private var addressBar: some View {
        HStack(spacing: 6) {
            Button {
                model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 36)
            }
            .disabled(!model.canGoBack)
            .opacity(model.canGoBack ? 1 : 0.35)
            .accessibilityLabel("后退")

            Button {
                model.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 34, height: 36)
            }
            .disabled(!model.canGoForward)
            .opacity(model.canGoForward ? 1 : 0.35)
            .accessibilityLabel("前进")

            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("输入网址或搜索", text: $model.address)
                    .font(.footnote)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .submitLabel(.go)
                    .focused($addressFocused)
                    .onSubmit {
                        addressFocused = false
                        model.submitAddress()
                    }
                Button {
                    if model.isLoading {
                        model.stopLoading()
                    } else {
                        model.reload()
                    }
                } label: {
                    Image(systemName: model.isLoading ? "xmark.circle.fill" : "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(model.isLoading ? "停止加载" : "刷新")
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Color(.secondarySystemBackground), in: Capsule())

            Menu {
                Button {
                    model.goHome()
                } label: {
                    Label("回到首页", systemImage: "house")
                }
                Button {
                    model.refreshDetectedLinks()
                } label: {
                    Label("重新识别页面链接", systemImage: "link.badge.plus")
                }
                if let url = model.currentURL ?? URL(string: model.address) {
                    Button {
                        UIApplication.shared.open(url)
                    } label: {
                        Label("在 Safari 打开", systemImage: "safari")
                    }
                    Button {
                        UIPasteboard.general.string = url.absoluteString
                    } label: {
                        Label("复制当前链接", systemImage: "doc.on.doc")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 19))
                    .frame(width: 34, height: 36)
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }

    @ViewBuilder
    private var detectedLinksOverlay: some View {
        if !model.detectedLinks.isEmpty {
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button {
                        let seed = model.detectedLinks.joined(separator: "\n")
                        DeepLinkRouter.shared.submit(seed: seed)
                    } label: {
                        Label("发现 \(model.detectedLinks.count) 个链接 · 加入云下载",
                              systemImage: "link.badge.plus")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().stroke(Color.accentColor.opacity(0.35), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
        }
    }
}

// MARK: - 收藏网址图标与编辑页

private struct FaviconView: View {
    let urlString: String

    private var faviconURL: URL? {
        var value = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.lowercased().hasPrefix("http://"), !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        guard let host = URL(string: value)?.host, !host.isEmpty else { return nil }
        return URL(string: "https://\(host)/favicon.ico")
    }

    var body: some View {
        if let faviconURL {
            AsyncImage(url: faviconURL) { phase in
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

private struct FavoriteEditorView: View {
    let existing: WebFavorite?
    let onSave: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var url: String
    @State private var error: String?

    init(existing: WebFavorite?, onSave: @escaping (String, String) -> Void) {
        self.existing = existing
        self.onSave = onSave
        _name = State(initialValue: existing?.name ?? "")
        _url = State(initialValue: existing?.url ?? "https://")
    }

    var body: some View {
        NavigationStack {
            Form {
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
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                }
            }
        }
    }

    private func save() {
        var value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            error = "请输入网址"
            return
        }
        if !value.lowercased().hasPrefix("http://"), !value.lowercased().hasPrefix("https://") {
            value = "https://" + value
        }
        guard let parsed = URL(string: value), let host = parsed.host, !host.isEmpty else {
            error = "网址格式不正确"
            return
        }
        let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        onSave(finalName.isEmpty ? host : finalName, parsed.absoluteString)
        dismiss()
    }
}