import SwiftUI
import WebKit
import UIKit

@MainActor
private final class LeakAvoider: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
final class WebBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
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
    /// 当前网页自动识别到的图标
    @Published var currentPageIconURL: String?
    /// 手动屏蔽广告选点模式是否开启
    @Published var isAdPickerActive = false
    /// 当前站点保存的手动屏蔽规则数量
    @Published var manualAdRuleCount = 0

    /// 地址栏正在输入时，不让页面跳转回写地址，避免打断输入
    var addressEditing = false

    private var _webView: WKWebView?
    var hasWebView: Bool { _webView != nil }

    private let adRules = WebAdRulesStore.shared
    private let userScripts = WebUserScriptsStore.shared
    private var progressObservation: NSKeyValueObservation?
    private var detectLinksTask: Task<Void, Never>?
    private var pageGeneration = 0
    private var injectedScriptGeneration = -1

    override init() {
        super.init()
    }

    @discardableResult
    func ensureWebView() -> WKWebView {
        if let existing = _webView { return existing }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let controller = WKUserContentController()
        controller.addUserScript(WKUserScript(source: Self.viewportFixScript,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
        controller.addUserScript(WKUserScript(source: Self.adBlockScript,
                                              injectionTime: .atDocumentStart,
                                              forMainFrameOnly: false))
        // 98堂镜像兼容：自动通过“确认访问”安全页，并把手机版模板切到桌面版（SHub 脚本依赖桌面版 DOM）
        controller.addUserScript(WKUserScript(source: Self.forumCompatScript,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        // SHub 快速默认进入：DOM 一解析完就跳增强界面，不等整页图片加载（也不等 didFinish 注入油猴脚本）
        controller.addUserScript(WKUserScript(source: Self.shubFastEnterScript,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        let handler = LeakAvoider(self)
        controller.add(handler, name: "adBlock")
        controller.add(handler, name: "userScriptGM")
        config.userContentController = controller

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // 固定网页大小：禁止捏合缩放
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
        webView.pageZoom = 1.0
        webView.customUserAgent = API115.userAgent
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
            let value = Double(webView.estimatedProgress)
            Task { @MainActor [weak self] in
                self?.progress = max(0, min(1, value))
            }
        }
        _webView = webView
        return webView
    }

    // MARK: 地址解析 / 导航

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
        detectLinksTask?.cancel()
        detectLinksTask = nil
        address = url.absoluteString
        addressEditing = false
        errorMessage = nil
        detectedLinks = []
        currentPageIconURL = nil
        isAdPickerActive = false
        manualAdRuleCount = 0
        isHome = false
        ensureWebView().load(URLRequest(url: url))
    }

    func submitAddress() {
        openInput(address)
    }

    func goHome() {
        detectLinksTask?.cancel()
        detectLinksTask = nil
        _webView?.stopLoading()
        isLoading = false
        errorMessage = nil
        detectedLinks = []
        currentPageIconURL = nil
        isAdPickerActive = false
        manualAdRuleCount = 0
        addressEditing = false
        isHome = true
    }

    func goBack() {
        guard let webView = _webView, webView.canGoBack else { return }
        webView.goBack()
    }

    func goForward() {
        guard let webView = _webView, webView.canGoForward else { return }
        webView.goForward()
    }

    func reload() {
        if let webView = _webView, webView.url != nil {
            errorMessage = nil
            webView.reload()
        } else if !address.isEmpty {
            openInput(address)
        }
    }

    func stopLoading() {
        _webView?.stopLoading()
        isLoading = false
    }

    func refreshDetectedLinks() {
        guard !isHome, _webView != nil else { return }
        detectLinks()
    }

    // MARK: 广告屏蔽

    func toggleAdPicker() {
        if isAdPickerActive { stopAdPicker() } else { startAdPicker() }
    }

    func startAdPicker() {
        guard !isHome, let webView = _webView else { return }
        isAdPickerActive = true
        Task { [weak self] in
            guard self != nil else { return }
            _ = try? await webView.evaluateJavaScript("window.__wbStartAdPicker && window.__wbStartAdPicker()")
        }
    }

    func stopAdPicker() {
        guard isAdPickerActive else { return }
        isAdPickerActive = false
        guard let webView = _webView else { return }
        Task { [weak self] in
            guard self != nil else { return }
            _ = try? await webView.evaluateJavaScript("window.__wbStopAdPicker && window.__wbStopAdPicker(false)")
        }
    }

    func clearManualAdRules() {
        let host = _webView?.url?.host ?? currentURL?.host ?? ""
        guard !host.isEmpty else { return }
        adRules.clear(host: host)
        refreshManualRuleCount(host: host)
        reload()
    }

    private func refreshManualRuleCount(host: String? = nil) {
        let h = host ?? _webView?.url?.host ?? currentURL?.host ?? ""
        manualAdRuleCount = h.isEmpty ? 0 : adRules.rules(for: h).count
    }

    private func applyManualAdRules() {
        guard !isHome, let webView = _webView else { return }
        let host = webView.url?.host ?? currentURL?.host ?? ""
        refreshManualRuleCount(host: host)
        guard !host.isEmpty else { return }
        let rules = adRules.rules(for: host)
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return }
        let js = "window.__wbApplyAdRules && window.__wbApplyAdRules(\(json));"
        Task { [weak self] in
            guard self != nil else { return }
            _ = try? await webView.evaluateJavaScript(js)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        detectLinksTask?.cancel()
        detectLinksTask = nil
        pageGeneration += 1
        injectedScriptGeneration = -1
        isLoading = true
        errorMessage = nil
        detectedLinks = []
        currentPageIconURL = nil
        isAdPickerActive = false
        updateNavigationState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        updateNavigationState()
        applyManualAdRules()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        progress = 1
        updateNavigationState()
        syncAddressAndTitle()
        // 再执行一次固定缩放脚本，覆盖站点加载后改写的 viewport
        Task { [weak self] in
            guard self != nil else { return }
            _ = try? await webView.evaluateJavaScript(Self.viewportFixScript)
        }
        detectLinks()
        applyManualAdRules()
        syncPageIcon()
        injectUserScriptsIfNeeded()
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

    // 支持 target="_blank" 的用户点击链接在当前 WebView 内打开；屏蔽脚本自动弹窗
    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil,
           navigationAction.navigationType == .linkActivated,
           let url = navigationAction.request.url {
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

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == "userScriptGM" {
            guard let body = message.body as? [String: Any] else { return }
            let scriptID = body["scriptId"] as? String ?? ""
            let key = body["key"] as? String ?? ""
            guard !scriptID.isEmpty, !key.isEmpty else { return }
            switch body["type"] as? String ?? "" {
            case "set":
                WebUserScriptGMStore.shared.set(scriptID: scriptID,
                                                key: key,
                                                rawJSON: body["value"] as? String ?? "null")
            case "delete":
                WebUserScriptGMStore.shared.remove(scriptID: scriptID, key: key)
            default:
                break
            }
            return
        }
        guard message.name == "adBlock" else { return }
        guard let body = message.body as? [String: Any] else { return }
        switch body["type"] as? String ?? "" {
        case "blocked":
            if let selector = body["selector"] as? String, !selector.isEmpty {
                let host = _webView?.url?.host ?? currentURL?.host ?? ""
                adRules.add(selector, host: host)
                refreshManualRuleCount(host: host)
            }
        case "exit":
            isAdPickerActive = false
        default:
            break
        }
    }

    private func handleFailure(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled { return }
        isLoading = false
        errorMessage = nsError.localizedDescription
        updateNavigationState()
    }

    private func updateNavigationState() {
        guard let webView = _webView else {
            canGoBack = false
            canGoForward = false
            return
        }
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        currentURL = webView.url
    }

    private func syncAddressAndTitle() {
        guard let webView = _webView else { return }
        if let url = webView.url {
            currentURL = url
            if !addressEditing { address = url.absoluteString }
        }
        title = webView.title ?? ""
    }

    private func syncPageIcon() {
        guard let webView = _webView else { return }
        let js = "(function(){try{var l=document.querySelector('link[rel~=\"icon\"],link[rel=\"shortcut icon\"],link[rel=\"apple-touch-icon\"],link[rel=\"apple-touch-icon-precomposed\"]');return l && l.href ? l.href : '';}catch(e){return '';}})()"
        Task { [weak self] in
            guard let self, !self.isHome else { return }
            let value = (try? await webView.evaluateJavaScript(js)) as? String
            if let value, !value.isEmpty {
                self.currentPageIconURL = value
            } else {
                self.currentPageIconURL = nil
            }
        }
    }

    // MARK: - 油猴用户脚本注入

    private func injectUserScriptsIfNeeded() {
        guard !isHome, let webView = _webView, let url = webView.url else { return }
        guard injectedScriptGeneration != pageGeneration else { return }
        injectedScriptGeneration = pageGeneration
        let matched = userScripts.matchingScripts(for: url)
        let matchedIDs = Set(matched.map(\.id))
        var candidates = matched
        // 内置 SHub 脚本即使当前域名不在列表里，也先在页面做一次轻量论坛特征预检：
        // 98堂镜像常会跳转到新域名，预检通过才注入完整脚本，避免 650KB 脚本在所有网页执行。
        if let builtin = userScripts.scripts.first(where: { $0.enabled && $0.builtin }),
           !matchedIDs.contains(builtin.id) {
            candidates.append(builtin)
        }
        guard !candidates.isEmpty else { return }
        let gen = pageGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            for script in candidates {
                guard self.pageGeneration == gen, !self.isHome else { return }
                if script.builtin && !matchedIDs.contains(script.id) {
                    let precheck = try? await webView.evaluateJavaScript(Self.forumPrecheckScript)
                    let isForum: Bool
                    if let value = precheck as? Bool {
                        isForum = value
                    } else if let number = precheck as? NSNumber {
                        isForum = number.boolValue
                    } else {
                        isForum = false
                    }
                    if !isForum {
                        DebugLog.shared.log("userscript", "跳过 \(script.name)：当前页面未识别为 98堂/镜像论坛")
                        continue
                    }
                }
                guard self.pageGeneration == gen, !self.isHome else { return }
                let js = Self.wrappedUserScript(script)
                do {
                    _ = try await webView.evaluateJavaScript(js)
                    DebugLog.shared.log("userscript", "注入成功 \(script.name) v\(script.version)")
                } catch {
                    DebugLog.shared.log("userscript", "注入失败 \(script.name): \(error.localizedDescription)")
                }
            }
        }
    }

    /// SHub 快速默认进入（documentEnd 执行，原生注入，先于油猴脚本的 didFinish 注入）：
    /// 98堂/镜像的原生版块页、帖子页在 DOM 解析完成时立刻跳转到 bgshview 增强界面，
    /// 避免“先完整加载原网站、再等油猴脚本注入后跳转”的等待。
    /// 与油猴脚本 prelude 共用 sessionStorage 防循环键：返回原版后 10 分钟内不再自动进入。
    private static let shubFastEnterScript = #"""
    (function(){
      try {
        var params;
        try { params = new URLSearchParams(location.search); } catch (e) { return; }
        if (params.get("bgshview")) return;
        if (window.__bgshAutoEnterRedirected) return;
        var skipUntil = 0;
        try { skipUntil = Number(sessionStorage.getItem("__bgshAutoEnterSkipUntil") || 0); } catch (e) {}
        if (Date.now() < skipUntil) return;
        var host = location.hostname.toLowerCase();
        var knownHost = /(^|\.(sehuatang\.(net|org)|sehuatang\.[a-z]+|98t\.la|98tang\.[a-z]+))$/i.test(host);
        var title = document.title || "";
        if (!knownHost && !/98堂|色花堂|原色花堂|sehuatang|98t/i.test(title)) return;
        var isThread = /mod=viewthread/.test(location.search) || /\/thread-\d+-/.test(location.pathname);
        var isForum = /mod=forumdisplay/.test(location.search) || /\/forum-\d+-/.test(location.pathname);
        if (!isThread && !isForum) return;
        var last = 0;
        try { last = Number(sessionStorage.getItem("__bgshAutoEnterAt") || 0); } catch (e) {}
        if (Date.now() - last < 4000) return;
        try { sessionStorage.setItem("__bgshAutoEnterAt", String(Date.now())); } catch (e) {}
        var target = new URL(location.href);
        target.searchParams.set("bgshview", isThread ? "reader" : "cards");
        target.searchParams.set("mobile", "no");
        window.__bgshAutoEnterRedirected = true;
        location.replace(target.href);
      } catch (e) {}
    })()
    """#

    /// 98堂镜像兼容脚本（documentEnd 执行）：
    /// 1. “确认访问 / Continue”安全页自动写入 _safe Cookie 并刷新；
    /// 2. 98堂/色花堂/98T 镜像的手机版页面自动写入 mobile=no 并切到桌面版模板。
    private static let forumCompatScript = #"""
    (function(){
      try {
        var bodyText = document.body ? (document.body.innerText || "") : "";
        var gateBtn = document.querySelector(".enter-btn");
        if (gateBtn && /即将访问|You are about to visit/i.test(bodyText)) {
          var sid = (typeof safeid !== "undefined" && safeid) ? String(safeid) : ((typeof window.safeid !== "undefined" && window.safeid) ? String(window.safeid) : "");
          if (sid) {
            var gateKey = "__tb_safe_gate_try";
            var lastGate = 0;
            try { lastGate = Number(sessionStorage.getItem(gateKey) || 0); } catch (e) {}
            if (Date.now() - lastGate > 8000) {
              try { sessionStorage.setItem(gateKey, String(Date.now())); } catch (e) {}
              document.cookie = "_safe=" + encodeURIComponent(sid) + "; path=/; max-age=31536000; SameSite=Lax";
              location.reload();
              return;
            }
          }
        }

        var host = location.hostname.toLowerCase();
        var titleText = document.title || "";
        var knownHost = /(^|\.)(sehuatang\.(net|org)|sehuatang\.[a-z]+|98t\.la|98tang\.[a-z]+)$/i.test(host);
        var brandedHostOrTitle = /sehuatang|98堂|原色花堂|色花堂|98t/i.test(host + " " + titleText);
        if (!knownHost && !brandedHostOrTitle) return;

        var u = new URL(location.href);
        var mobileParam = u.searchParams.get("mobile");
        var mobileTitle = /手机版|Mobile/i.test(titleText);
        var desktopScaffold = !!document.querySelector("#wp #hd, #hd #nv, #threadlisttableid, #scbar_form, #scform_form");
        if (mobileParam === "no" && desktopScaffold) {
          document.cookie = "mobile=no; path=/; max-age=31536000; SameSite=Lax";
          return;
        }
        var looksMobile = mobileParam === "2" || mobileTitle || !desktopScaffold;
        if (!looksMobile || mobileParam === "no") return;

        var deskKey = "__tb_desktop_redirect_try";
        var lastDesk = 0;
        try { lastDesk = Number(sessionStorage.getItem(deskKey) || 0); } catch (e) {}
        if (Date.now() - lastDesk < 6000) return;
        try { sessionStorage.setItem(deskKey, String(Date.now())); } catch (e) {}
        document.cookie = "mobile=no; path=/; max-age=31536000; SameSite=Lax";
        u.searchParams.set("mobile", "no");
        location.replace(u.href);
      } catch (e) {}
    })()
    """#

    /// 轻量论坛特征预检（与内置 SHub 脚本的 isTargetForumDocument 对应，但不依赖域名白名单）
    private static let forumPrecheckScript = #"""
    (function(){
      try {
        if (window.top !== window.self) return false;
        var generator = (document.querySelector('meta[name="generator"]') || {}).content || "";
        var discuz = (/discuz/i.test(generator) ? 1 : 0)
          + (document.querySelector("#wp #hd, #hd #nv, #threadlisttableid, #scbar_form, #scform_form") ? 1 : 0)
          + (document.querySelector('script[src*="static/js/common.js"], link[href*="style_1_common.css"], a[href*="discuz.net"]') ? 1 : 0);
        if (discuz < 1) return false;
        var chrome = Array.prototype.slice.call(document.querySelectorAll("#hd, #nv, #ft"));
        var identity = [(document.querySelector('meta[property="og:site_name"]') || {}).content || ""]
          .concat(chrome.map(function(n){ return n.textContent || ""; })).join(" ");
        var known = /(^|\.)(sehuatang\.(net|org)|sehuatang\.[a-z]+|98t\.la|98tang\.[a-z]+)$/i.test(location.hostname);
        if (known) return true;
        var branded = /98堂|原色花堂|色花堂|sehuatang|\b98t\b/i.test(identity);
        if (branded) return true;
        var sig = {"95":"综合讨论区","141":"网友原创区","143":"求片问答悬赏区","145":"自提字幕区","146":"自译字幕区","155":"原创自拍区"};
        var matched = {};
        document.querySelectorAll('a[href*="fid="], a[href*="forum-"]').forEach(function(a){
          var href = a.getAttribute("href") || "";
          var m = href.match(/[?&]fid=(\d+)(?:&|$)/) || href.match(/forum-(\d+)-/);
          var fid = m && m[1];
          if (fid && sig[fid] && a.textContent.trim() === sig[fid]) matched[fid] = 1;
        });
        return Object.keys(matched).length >= 3;
      } catch (e) { return false; }
    })()
    """#

    private static func jsStringLiteral(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
           let text = String(data: data, encoding: .utf8), text.count >= 2 {
            return String(text.dropFirst().dropLast())
        }
        return "\"\""
    }

    private static func wrappedUserScript(_ script: WebUserScript) -> String {
        let id = script.id.uuidString.replacingOccurrences(of: "-", with: "")
        let scriptIDLiteral = jsStringLiteral(script.id.uuidString)
        let nameLiteral = jsStringLiteral(script.name)
        let versionLiteral = jsStringLiteral(script.version)
        let initialValues = WebUserScriptGMStore.shared.rawValues(for: script.id)
        let gmLiteral: String
        if let data = try? JSONSerialization.data(withJSONObject: initialValues),
           let json = String(data: data, encoding: .utf8) {
            gmLiteral = json
        } else {
            gmLiteral = "{}"
        }
        let shim = """
        (function(){
          try {
            var prefix = "__userscript_\(id)_";
            var scriptID = \(scriptIDLiteral);
            var mem = {};
            var initial = \(gmLiteral);
            window.__gmInitial = initial;
            window.unsafeWindow = window;
            window.GM_info = { script: { name: \(nameLiteral), version: \(versionLiteral) } };
            window.GM_getValue = function(k, d) {
              try {
                if (Object.prototype.hasOwnProperty.call(initial, k)) return JSON.parse(initial[k]);
              } catch (e) {}
              try { var raw = localStorage.getItem(prefix + k); return raw === null ? d : JSON.parse(raw); }
              catch (e) { return (k in mem) ? mem[k] : d; }
            };
            window.GM_setValue = function(k, v) {
              var raw;
              try { raw = JSON.stringify(v); if (raw === undefined) raw = "null"; } catch (e) { raw = "null"; }
              try { localStorage.setItem(prefix + k, raw); } catch (e) {}
              try { initial[k] = raw; } catch (e) {}
              try { mem[k] = v; } catch (e) {}
              try { window.webkit.messageHandlers.userScriptGM.postMessage({ type: "set", scriptId: scriptID, key: k, value: raw }); } catch (e) {}
            };
            window.GM_deleteValue = function(k) {
              try { localStorage.removeItem(prefix + k); } catch (e) {}
              try { delete initial[k]; } catch (e) {}
              try { delete mem[k]; } catch (e) {}
              try { window.webkit.messageHandlers.userScriptGM.postMessage({ type: "delete", scriptId: scriptID, key: k }); } catch (e) {}
            };
            window.GM_listValues = function() {
              var out = [];
              try { out = Object.keys(initial).slice(); } catch (e) {}
              try { for (var i = 0; i < localStorage.length; i++) { var key = localStorage.key(i); if (key && key.indexOf(prefix) === 0) { var kk = key.slice(prefix.length); if (out.indexOf(kk) < 0) out.push(kk); } } } catch (e) {}
              for (var k in mem) { if (out.indexOf(k) < 0) out.push(k); }
              return out;
            };
            window.GM_addStyle = function(css) {
              var style = document.createElement('style');
              style.textContent = css;
              (document.head || document.documentElement).appendChild(style);
              return style;
            };
            window.GM_log = function() { try { console.log.apply(console, arguments); } catch (e) {} };
          } catch (e) {}
        })();
        """
        return "(function(){\n" + shim + "\ntry {\n" + script.code + "\n} catch (e) { try { console.error('userscript error', e); } catch (_) {} }\n})();\nundefined;"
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
        const text = document.body ? (document.body.textContent || '') : '';
        const re = /(magnet:\?[^\s"'<>]+|ed2k:\/\/\|[^\s"'<>]+|https?:\/\/(?:[a-z0-9-]+\.)*(?:115|115cdn|anxia)\.com\/s\/[^\s"'<>]+)/gi;
        let m;
        while ((m = re.exec(text)) !== null) add(m[1]);
      } catch (e) {}
      return JSON.stringify(out.slice(0, 200));
    })();
    """#

    private func detectLinks() {
        detectLinksTask?.cancel()
        detectLinksTask = nil
        guard let webView = _webView else { return }
        let gen = pageGeneration
        detectLinksTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.scanLinks(webView: webView, generation: gen)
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
        } catch {}
    }

    // MARK: - 注入脚本（固定缩放 / 自动去广告 / 手动选点去广告）

    private static let viewportFixScript = #"""
    (function() {
      function apply() {
        try {
          var head = document.head || document.documentElement;
          if (!head) return;
          var meta = document.querySelector('meta[name="viewport"]');
          if (!meta) {
            meta = document.createElement('meta');
            meta.setAttribute('name', 'viewport');
            head.appendChild(meta);
          }
          meta.setAttribute('content', 'width=device-width, initial-scale=1.0, minimum-scale=1.0, maximum-scale=1.0, user-scalable=no');
          var style = document.getElementById('__wb_fixed_size');
          if (!style) {
            style = document.createElement('style');
            style.id = '__wb_fixed_size';
            head.appendChild(style);
          }
          style.textContent = 'html, body { -webkit-text-size-adjust: 100% !important; text-size-adjust: 100% !important; }';
        } catch (e) {}
      }
      apply();
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', apply);
      setTimeout(apply, 400);
    })();
    """#

    private static let adBlockScript = #"""
    (function() {
      if (window.__wbAdBlockInstalled) return;
      window.__wbAdBlockInstalled = true;

      const AD_TOKEN = /(^|[\s_-])(ad|ads|advert|advertisement|advertising|adbox|adslot|adunit|adwrap|adbanner|adsbygoogle|sponsor|sponsored)([\s_-]|$)/i;
      const AD_IFRAME = /(doubleclick|googlesyndication|googleads|adservice|ad-system|adsystem|adnxs|taboola|outbrain|googletag|amazon-adsystem|admaster|miaozhen)/i;

      function ensureAutoStyle() {
        var style = document.getElementById('__wb_auto_ad_css');
        if (!style) {
          style = document.createElement('style');
          style.id = '__wb_auto_ad_css';
          (document.head || document.documentElement).appendChild(style);
        }
        style.textContent = 'ins.adsbygoogle, .adsbygoogle, [id^="google_ads_"], [id^="div-gpt-ad"], [id^="ad-slot"], [id^="ad_slot"], [data-ad-client], [data-ad-slot], [class*="adsbygoogle"], iframe[src*="doubleclick.net"], iframe[src*="googlesyndication.com"], iframe[src*="adservice.google"], iframe[src*="googleads"] { display: none !important; }';
      }

      function hide(el) {
        if (!el || el === document.body || el === document.documentElement) return;
        try { el.style.setProperty('display', 'none', 'important'); } catch (e) {}
        try { el.setAttribute('data-wb-hidden', '1'); } catch (e) {}
      }

      function checkElement(el) {
        if (!el || el.nodeType !== 1 || el.getAttribute('data-wb-hidden') === '1') return;
        var meta = (el.id || '') + ' ' + (typeof el.className === 'string' ? el.className : '');
        if (el.tagName === 'IFRAME') {
          var src = (el.getAttribute('src') || '').toLowerCase();
          if (AD_IFRAME.test(src) || AD_TOKEN.test(meta)) hide(el);
          return;
        }
        if (!AD_TOKEN.test(meta)) return;
        if (el.tagName === 'VIDEO' || el.tagName === 'MAIN' || el.tagName === 'ARTICLE' || el.tagName === 'BODY') return;
        try {
          var text = el.textContent || '';
          if (text.length > 1500) return;
          if (el.querySelector && el.querySelector('video, main, article')) return;
        } catch (e) {}
        hide(el);
      }

      function scan(root) {
        if (!root) return;
        if (root.nodeType === 1) checkElement(root);
        var els = [];
        try {
          els = root.querySelectorAll ? root.querySelectorAll('iframe,ins,div,aside,section,span,a,img') : [];
        } catch (e) { return; }
        for (var i = 0; i < els.length; i++) {
          checkElement(els[i]);
        }
      }

      window.__wbApplyAdRules = function(rules) {
        var style = document.getElementById('__wb_manual_ad_css');
        if (!style) {
          style = document.createElement('style');
          style.id = '__wb_manual_ad_css';
          (document.head || document.documentElement).appendChild(style);
        }
        var list = Array.isArray(rules) ? rules : [];
        style.textContent = list.filter(function(s) { return !!s; }).map(function(s) {
          return s + ' { display: none !important; }';
        }).join('\n');
      };

      // ---- 手动选点屏蔽 ----
      var picking = false;
      var pickerBar = null;

      function cssEscape(value) {
        if (window.CSS && CSS.escape) return CSS.escape(value);
        return String(value).replace(/[^a-zA-Z0-9_-]/g, '\\$&');
      }

      function buildSelector(el) {
        try {
          if (el.id) {
            var idSel = '#' + cssEscape(el.id);
            if (document.querySelectorAll(idSel).length === 1) return idSel;
          }
        } catch (e) {}
        var path = [];
        var node = el;
        for (var depth = 0; depth < 5 && node && node.nodeType === 1 && node !== document.body && node !== document.documentElement; depth++) {
          var seg = node.tagName.toLowerCase();
          var cls = typeof node.className === 'string'
            ? node.className.trim().split(/\s+/).filter(Boolean).slice(0, 2)
            : [];
          if (cls.length) seg += '.' + cls.map(cssEscape).join('.');
          var parent = node.parentElement;
          if (parent) {
            var siblings = Array.prototype.slice.call(parent.children).filter(function(c) { return c.tagName === node.tagName; });
            if (siblings.length > 1) seg += ':nth-of-type(' + (siblings.indexOf(node) + 1) + ')';
          }
          path.unshift(seg);
          var candidate = path.join(' > ');
          try {
            if (document.querySelectorAll(candidate).length === 1) return candidate;
          } catch (e) {}
          node = parent;
        }
        return path.join(' > ');
      }

      function ensurePickerBar() {
        if (pickerBar) { pickerBar.style.display = 'flex'; return; }
        pickerBar = document.createElement('div');
        pickerBar.id = '__wb_ad_picker_bar';
        pickerBar.style.cssText = 'position:fixed;left:0;right:0;bottom:0;z-index:2147483647;background:rgba(20,20,20,.94);color:#fff;font:14px -apple-system,sans-serif;padding:10px 14px;display:flex;align-items:center;gap:10px;box-sizing:border-box;';
        var label = document.createElement('span');
        label.textContent = '点选要屏蔽的广告元素';
        label.style.flex = '1';
        var btn = document.createElement('button');
        btn.type = 'button';
        btn.textContent = '退出';
        btn.style.cssText = 'padding:7px 14px;border:0;border-radius:8px;background:#fff;color:#111;font-weight:600;';
        btn.addEventListener('click', function(e) {
          e.preventDefault();
          e.stopPropagation();
          window.__wbStopAdPicker(true);
        }, true);
        pickerBar.appendChild(label);
        pickerBar.appendChild(btn);
        (document.body || document.documentElement).appendChild(pickerBar);
      }

      function removePickerBar() {
        if (pickerBar && pickerBar.parentNode) pickerBar.parentNode.removeChild(pickerBar);
        pickerBar = null;
      }

      function onPickerClick(e) {
        if (!picking) return;
        if (pickerBar && pickerBar.contains(e.target)) return;
        var el = e.target && e.target.nodeType === 1 ? e.target : (e.target && e.target.parentElement);
        if (!el || el === document.body || el === document.documentElement) return;
        e.preventDefault();
        e.stopPropagation();
        try { e.stopImmediatePropagation(); } catch (err) {}
        var selector = buildSelector(el);
        if (!selector) return;
        hide(el);
        try {
          window.webkit.messageHandlers.adBlock.postMessage({ type: 'blocked', selector: selector });
        } catch (err) {}
      }

      window.__wbStartAdPicker = function() {
        if (picking) return;
        picking = true;
        ensurePickerBar();
        document.addEventListener('click', onPickerClick, true);
      };

      window.__wbStopAdPicker = function(notify) {
        if (!picking) return;
        picking = false;
        document.removeEventListener('click', onPickerClick, true);
        removePickerBar();
        if (notify) {
          try { window.webkit.messageHandlers.adBlock.postMessage({ type: 'exit' }); } catch (e) {}
        }
      };

      function boot() {
        ensureAutoStyle();
        scan(document);
        applyManualRulesCurrent();
        if (!window.__wbAdObserver) {
          var pendingRoots = [];
          window.__wbAdObserver = new MutationObserver(function(mutations) {
            for (var i = 0; i < mutations.length; i++) {
              var added = mutations[i].addedNodes;
              if (!added) continue;
              for (var j = 0; j < added.length; j++) {
                var node = added[j];
                if (node && node.nodeType === 1) pendingRoots.push(node);
              }
            }
            if (pendingRoots.length === 0 || window.__wbAdScanScheduled) return;
            window.__wbAdScanScheduled = true;
            setTimeout(function() {
              window.__wbAdScanScheduled = false;
              var batch = pendingRoots;
              pendingRoots = [];
              if (batch.length > 50) {
                scan(document);
                return;
              }
              for (var k = 0; k < batch.length; k++) {
                if (batch[k].isConnected) scan(batch[k]);
              }
            }, 200);
          });
          try {
            window.__wbAdObserver.observe(document.documentElement, { childList: true, subtree: true });
          } catch (e) {}
        }
      }

      function applyManualRulesCurrent() {
        try {
          if (Array.isArray(window.__wbInitialAdRules)) window.__wbApplyAdRules(window.__wbInitialAdRules);
        } catch (e) {}
      }

      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', boot);
      } else {
        boot();
      }
    })();
    """#
}

// MARK: - 页面视图

private struct WebViewContainer: UIViewRepresentable {
    let model: WebBrowserModel

    func makeUIView(context: Context) -> WKWebView {
        model.ensureWebView()
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct WebBrowserView: View {
    @StateObject private var model = WebBrowserModel()
    @ObservedObject private var favorites = WebFavoritesStore.shared
    @ObservedObject private var userScripts = WebUserScriptsStore.shared
    @FocusState private var addressFocused: Bool
    @State private var homeQuery = ""
    @State private var favoriteEditor: FavoriteEditorRequest?
    @State private var showUserScripts = false
    @State private var showTopBar = true
    @State private var topBarHideTask: Task<Void, Never>?

    private struct FavoriteEditorRequest: Identifiable {
        let id = UUID()
        let existing: WebFavorite?
        let suggested: WebFavorite?
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.isHome && showTopBar {
                VStack(spacing: 0) {
                    addressBar
                    if model.isLoading {
                        ProgressView(value: model.progress)
                            .progressViewStyle(.linear)
                            .tint(.accentColor)
                    }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            ZStack {
                if !model.isHome || model.hasWebView {
                    WebViewContainer(model: model)
                        .opacity(model.isHome ? 0 : 1)
                        .allowsHitTesting(!model.isHome)
                }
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
            .sheet(isPresented: $showUserScripts, onDismiss: {
                if !model.isHome { model.reload() }
            }) {
                UserScriptManagerView(currentPageURL: model.isHome ? nil : (model.currentURL ?? URL(string: model.address)))
            }
        }
        .background(Color(.systemBackground))
        .toolbar(.hidden, for: .navigationBar)
        .background(TabBarReselectWatcher())
        .onChange(of: addressFocused) { _, focused in
            model.addressEditing = focused
            if focused {
                topBarHideTask?.cancel()
            } else if !model.isHome {
                wakeTopBar()
            }
        }
        .onChange(of: model.isHome) { _, home in
            topBarHideTask?.cancel()
            if home {
                showTopBar = true
            } else {
                wakeTopBar()
            }
        }
        .onChange(of: model.pendingLinkToAdd) { _, link in
            guard let link, !link.isEmpty else { return }
            model.pendingLinkToAdd = nil
            DeepLinkRouter.shared.submit(seed: link)
        }
        .onReceive(NotificationCenter.default.publisher(for: .webBrowserTabReselected)) { _ in
            if !model.isHome {
                wakeTopBar()
            }
        }
        .sheet(item: $favoriteEditor) { request in
            FavoriteEditorView(existing: request.existing, suggested: request.suggested) { name, url, icon in
                if let existing = request.existing {
                    favorites.update(existing, name: name, url: url, iconURL: icon)
                } else {
                    favorites.add(name: name, url: url, iconURL: icon)
                }
            }
        }
    }

    /// 显示顶部地址栏，并在 3.5 秒无操作后自动隐藏；再次点击底部「网页」标签可重新唤醒
    private func wakeTopBar() {
        topBarHideTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) { showTopBar = true }
        topBarHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, !addressFocused, !model.isHome else { return }
            withAnimation(.easeInOut(duration: 0.18)) { showTopBar = false }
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

                HStack {
                    Spacer()
                    Button {
                        showUserScripts = true
                    } label: {
                        Label("油猴脚本（\(userScripts.scripts.filter { $0.enabled }.count)）",
                              systemImage: "puzzlepiece.extension")
                            .font(.footnote.weight(.medium))
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.top, -8)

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
                FaviconView(urlString: favorite.url, iconURL: favorite.iconURL)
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
                favoriteEditor = FavoriteEditorRequest(existing: favorite, suggested: nil)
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
            favoriteEditor = FavoriteEditorRequest(existing: nil, suggested: nil)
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
        HStack(spacing: 5) {
            Button {
                model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 30, height: 36)
            }
            .disabled(!model.canGoBack)
            .opacity(model.canGoBack ? 1 : 0.35)
            .accessibilityLabel("后退")

            Button {
                model.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 30, height: 36)
            }
            .disabled(!model.canGoForward)
            .opacity(model.canGoForward ? 1 : 0.35)
            .accessibilityLabel("前进")

            HStack(spacing: 5) {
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
            .padding(.horizontal, 9)
            .frame(height: 36)
            .background(Color(.secondarySystemBackground), in: Capsule())

            Button {
                model.goHome()
            } label: {
                Image(systemName: "house")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 30, height: 36)
            }
            .accessibilityLabel("一键返回首页")

            Menu {
                Button {
                    favoriteCurrentPage()
                } label: {
                    Label("收藏当前网页", systemImage: "star.badge.plus")
                }
                Button {
                    model.refreshDetectedLinks()
                } label: {
                    Label("重新识别页面链接", systemImage: "link.badge.plus")
                }
                Button {
                    showUserScripts = true
                } label: {
                    Label("油猴脚本（\(userScripts.scripts.filter { $0.enabled }.count)）",
                          systemImage: "puzzlepiece.extension")
                }
                if model.isAdPickerActive {
                    Button {
                        model.stopAdPicker()
                    } label: {
                        Label("退出手动屏蔽", systemImage: "hand.tap")
                    }
                } else {
                    Button {
                        model.startAdPicker()
                    } label: {
                        Label("手动屏蔽广告", systemImage: "hand.tap")
                    }
                }
                if model.manualAdRuleCount > 0 {
                    Button(role: .destructive) {
                        model.clearManualAdRules()
                    } label: {
                        Label("清除本站手动屏蔽（\(model.manualAdRuleCount)）", systemImage: "trash")
                    }
                }
                Divider()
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
                    .frame(width: 30, height: 36)
            }
            .accessibilityLabel("更多")
        }
        .padding(.horizontal, 8)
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

    private func favoriteCurrentPage() {
        guard let url = model.currentURL ?? URL(string: model.address),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        let name = model.title.isEmpty ? (url.host ?? "网站") : model.title
        let suggested = WebFavorite(name: name, url: url.absoluteString, iconURL: model.currentPageIconURL)
        favoriteEditor = FavoriteEditorRequest(existing: nil, suggested: suggested)
    }
}