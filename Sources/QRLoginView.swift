import SwiftUI
import CoreImage

struct QRLoginView: View {
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.scenePhase) private var scenePhase
    /// 记住上次选择的登录类型，默认 iPhone 原生端
    @AppStorage("login.type") private var loginTypeRaw = LoginType.ios.rawValue

    @State private var token: QRToken?
    @State private var status = 0
    @State private var message = ""
    @State private var hint = ""
    @State private var loading = false
    @State private var networkError = false
    @State private var autoRefreshCount = 0
    /// 每次重新取码自增，用来作废旧轮询任务的结果，避免旧任务把状态写回界面
    @State private var generation = 0
    @State private var pollTask: Task<Void, Never>?

    /// 服务端明确返回「二维码已过期」时最多自动换码的次数
    private let maxAutoRefresh = 3
    private let pollInterval: UInt64 = 1_500_000_000
    /// 单个二维码最多轮询次数（约 3 分钟），到点停下等用户手动刷新，不无限请求
    private let maxPollsPerCode = 120

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                VStack(spacing: 6) {
                    Text("115 云下载 Local")
                        .font(.title2.bold())
                    Text("App 内扫码，直连 115，不需要服务器")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 20)

                loginTypePicker

                qrView

                if UserDefaults.standard.bool(forKey: "needsReloginHint") {
                    Text("检测到旧版登录态，已自动退出，请重新扫码")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }

                Text(statusText)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(status == 2 ? Color.green : Color.secondary)

                if !hint.isEmpty {
                    Text(hint)
                        .font(.caption2)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.orange)
                }

                if !message.isEmpty {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button {
                    autoRefreshCount = 0
                    Task { await start(resetAutoRefresh: true) }
                } label: {
                    Label("刷新二维码", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .disabled(loading)

                Button {
                    importFromClipboard()
                } label: {
                    Label("从剪贴板导入登录信息", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .disabled(loading)

                Spacer()

                Text("登录态保存在本机 Keychain，退出后即清除。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 12)
            }
            .padding(.horizontal, 24)
            .navigationBarHidden(true)
        }
        .task { await start(resetAutoRefresh: true) }
        .onChange(of: loginTypeRaw) { _, _ in
            // 切换登录类型：立即作废旧轮询并重新获取二维码
            autoRefreshCount = 0
            Task { await start(resetAutoRefresh: true) }
        }
        .onDisappear {
            generation += 1
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private var loginType: LoginType {
        LoginType(rawValue: loginTypeRaw) ?? .ios
    }

    private var loginTypePicker: some View {
        VStack(spacing: 4) {
            Menu {
                ForEach(LoginType.allCases) { type in
                    Button {
                        guard type.rawValue != loginTypeRaw else { return }
                        loginTypeRaw = type.rawValue
                    } label: {
                        if type == loginType {
                            Label(type.title, systemImage: "checkmark")
                        } else {
                            Text(type.title)
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "person.crop.circle")
                    Text("登录类型：\(loginType.title)")
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: Capsule())
            }
            Text(loginType.note)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 8)
        }
    }

    @ViewBuilder
    private var qrView: some View {
        if let token, let image = Self.makeQR(token.qrcode) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 220, height: 220)
                .padding(12)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
        } else if networkError && !loading {
            VStack(spacing: 8) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text("二维码加载失败")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 220, height: 220)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        } else {
            ProgressView()
                .frame(width: 220, height: 220)
        }
    }

    /// 从另一个 App（如 98tang）复制的 115 Cookie 直接登录，共用同一个会话。
    @MainActor
    private func importFromClipboard() {
        let raw = UIPasteboard.general.string ?? ""
        guard let cleaned = AuthStore.cleanedCookie(from: raw) else {
            message = "剪贴板里没有有效的 115 登录信息（需要 UID/CID/SEID/KID，且不能是 _A1_ 网页会话）"
            return
        }
        generation += 1
        pollTask?.cancel()
        pollTask = nil
        message = ""
        hint = ""
        auth.save(cookie: cleaned)
    }

    private var statusText: String {
        if networkError {
            return "网络异常，请检查网络后点击“刷新二维码”"
        }
        switch status {
        case 0: return "打开 115 App → 扫一扫"
        case 1: return "已扫码，请在手机上确认"
        case 2: return "登录成功，正在保存…"
        case 3: return "二维码已过期"
        case 4: return "已取消登录"
        case 5: return "登录失败，请刷新重试"
        default: return "等待扫码…"
        }
    }

    // MARK: - 取码与轮询

    @MainActor
    private func start(resetAutoRefresh: Bool) async {
        generation += 1
        let gen = generation
        let type = loginType
        pollTask?.cancel()
        pollTask = nil
        if resetAutoRefresh {
            autoRefreshCount = 0
        }
        loading = true
        message = ""
        hint = ""
        networkError = false
        status = 0

        do {
            UserDefaults.standard.set(false, forKey: "needsReloginHint")
            let fresh = try await API115.qrToken()
            guard gen == generation else { return }
            token = fresh
            status = 0
            loading = false
            pollTask = Task { await runPoll(for: fresh, type: type, generation: gen) }
        } catch {
            guard gen == generation else { return }
            loading = false
            token = nil
            networkError = true
            message = Self.friendlyMessage(for: error)
        }
    }

    private enum PollStop {
        case success
        case expired
        case denied
        case failed
        case timeout
        case network
        case aborted
    }

    @MainActor
    private func runPoll(for initialToken: QRToken, type: LoginType, generation gen: Int) async {
        var current = initialToken
        while gen == generation && !Task.isCancelled {
            let stop = await pollOnce(current, type: type, generation: gen)
            if gen != generation || Task.isCancelled { return }

            switch stop {
            case .aborted, .success, .denied, .failed, .timeout, .network:
                // 只有服务端明确返回「已过期」才自动换码；取消 / 失败 / 超时 / 网络异常都停在这里，
                // 保留上面的提示与手动“刷新二维码”按钮。
                return
            case .expired:
                guard autoRefreshCount < maxAutoRefresh else {
                    message = "二维码已多次过期，已停止自动刷新，请手动点击“刷新二维码”"
                    return
                }
                autoRefreshCount += 1
                hint = "二维码已过期，正在自动刷新（\(autoRefreshCount)/\(maxAutoRefresh)）…"
                do {
                    try await Task.sleep(nanoseconds: 800_000_000)
                } catch {
                    return
                }
                if gen != generation { return }
                loading = true
                do {
                    let fresh = try await API115.qrToken()
                    guard gen == generation else { return }
                    current = fresh
                    token = fresh
                    status = 0
                    message = ""
                    hint = ""
                    networkError = false
                    loading = false
                } catch {
                    guard gen == generation else { return }
                    loading = false
                    hint = ""
                    status = 3
                    networkError = true
                    message = "自动刷新失败：\(Self.friendlyMessage(for: error))"
                    return
                }
            }
        }
    }

    @MainActor
    private func pollOnce(_ token: QRToken, type: LoginType, generation gen: Int) async -> PollStop {
        for _ in 0..<maxPollsPerCode {
            do {
                try await Task.sleep(nanoseconds: pollInterval)
            } catch {
                return .aborted
            }
            if Task.isCancelled || gen != generation { return .aborted }
            guard scenePhase == .active else { continue }

            do {
                let value = try await API115.qrStatus(token)
                if Task.isCancelled || gen != generation { return .aborted }
                networkError = false
                status = value

                switch value {
                case 2:
                    do {
                        let cookie = try await API115.qrLogin(uid: token.uid, type: type)
                        if gen != generation { return .aborted }
                        message = ""
                        hint = ""
                        auth.save(cookie: cookie)
                        return .success
                    } catch {
                        if Task.isCancelled || gen != generation { return .aborted }
                        status = 5
                        message = "登录失败：\(Self.friendlyMessage(for: error))，请点击“刷新二维码”重试"
                        return .failed
                    }
                case 3:
                    return .expired
                case 4:
                    message = "已在手机上取消登录，可点击“刷新二维码”重新开始"
                    return .denied
                case 5:
                    message = "登录失败，请点击“刷新二维码”重试"
                    return .failed
                default:
                    continue
                }
            } catch {
                if Task.isCancelled || gen != generation { return .aborted }
                networkError = true
                message = Self.friendlyMessage(for: error)
                return .network
            }
        }
        message = "等待确认超时，请点击“刷新二维码”重新获取"
        return .timeout
    }

    private static func friendlyMessage(for error: Error) -> String {
        if let apiError = error as? API115Error {
            switch apiError {
            case .sessionExpired:
                return "登录已失效，请重新扫码登录"
            case .http(let code):
                return "服务器返回 HTTP \(code)，请稍后点击“刷新二维码”重试"
            default:
                return apiError.localizedDescription
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "网络未连接，请检查网络后点击“刷新二维码”"
            case .timedOut:
                return "网络超时，请检查网络后点击“刷新二维码”"
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return "无法连接 115 服务器，请检查网络后点击“刷新二维码”"
            case .cancelled:
                return "请求已取消"
            default:
                return "网络异常，请检查网络后点击“刷新二维码”"
            }
        }
        return error.localizedDescription
    }

    /// CIContext 创建开销大，静态复用
    private static let qrContext = CIContext()

    static func makeQR(_ text: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = qrContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
