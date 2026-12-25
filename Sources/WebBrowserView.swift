import SwiftUI
import WebKit
import UIKit

/// 内置网页浏览页：底部「网页」标签使用，支持地址栏输入 / 搜索、前进后退、刷新、停止、
/// 在 Safari 打开、复制链接和回到 115 首页。
@MainActor
final class WebBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    static let homeURLString = "https://115.com"

    @Published var address: String = WebBrowserModel.homeURLString
    @Published var title: String = ""
    @Published var currentURL: URL?
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var errorMessage: String?

    /// 地址栏正在输入时，不让页面跳转回写地址，避免打断输入
    var addressEditing = false

    let webView: WKWebView
    private var didLoadInitial = false
    private var progressObservation: NSKeyValueObservation?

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

    func loadInitialIfNeeded() {
        guard !didLoadInitial else { return }
        didLoadInitial = true
        loadHome()
    }

    func loadHome() {
        guard let url = URL(string: Self.homeURLString) else { return }
        address = url.absoluteString
        load(url)
    }

    func submitAddress() {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let url: URL?
        if let candidate = URL(string: text),
           let scheme = candidate.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            url = candidate
        } else if text.contains("."), !text.contains(" ") {
            url = URL(string: "https://" + text)
        } else {
            var comps = URLComponents(string: "https://www.baidu.com/s")!
            comps.queryItems = [URLQueryItem(name: "wd", value: text)]
            url = comps.url
        }
        guard let url else {
            errorMessage = "网址无效"
            return
        }
        address = url.absoluteString
        load(url)
    }

    func load(_ url: URL) {
        errorMessage = nil
        addressEditing = false
        webView.load(URLRequest(url: url))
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
        } else if let url = URL(string: address) {
            load(url)
        }
    }

    func stopLoading() {
        webView.stopLoading()
        isLoading = false
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        errorMessage = nil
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
}

struct WebBrowserView: View {
    @StateObject private var model = WebBrowserModel()
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            addressBar
            if model.isLoading {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
            }
            ZStack {
                WebViewContainer(model: model)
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
            }
        }
        .background(Color(.systemBackground))
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { model.loadInitialIfNeeded() }
        .onChange(of: addressFocused) { _, focused in
            model.addressEditing = focused
        }
    }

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
                    if let url = model.currentURL ?? URL(string: model.address) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("在 Safari 打开", systemImage: "safari")
                }
                Button {
                    let value = model.currentURL?.absoluteString ?? model.address
                    UIPasteboard.general.string = value
                } label: {
                    Label("复制当前链接", systemImage: "doc.on.doc")
                }
                Divider()
                Button {
                    model.loadHome()
                } label: {
                    Label("回到 115 首页", systemImage: "house")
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
}

private struct WebViewContainer: UIViewRepresentable {
    let model: WebBrowserModel

    func makeUIView(context: Context) -> WKWebView {
        model.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}