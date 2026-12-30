import SwiftUI
import UIKit

private enum SettingsConfirmation {
    case logout
    case clearHistory
    case importCookie(String)
}

struct SettingsView: View {
    @EnvironmentObject private var auth: AuthStore

    @State private var tests: [(String, Bool)] = []
    @State private var confirmation: SettingsConfirmation?
    @State private var historyError: String?
    @State private var cookieNotice: String?

    @ObservedObject private var gestureStore = PlaybackGestureStore.shared

    @AppStorage("player.resume") private var resumeEnabled = true
    /// 播放模式（关闭 / 顺序 / 列表循环 / 单集循环 / 随机）
    @AppStorage(PlaybackPreferenceKeys.playMode) private var playModeRaw = PlaybackPlayMode.off.rawValue
    /// 自动跳过片头 / 片尾的秒数（0 = 关闭）
    @AppStorage("player.skipIntro") private var skipIntro = 0
    @AppStorage("player.skipOutro") private var skipOutro = 0

    @State private var decoding = VideoDecoding.saved
    @State private var readahead = ReadaheadLevel.saved
    @State private var cacheStorageMode = CacheStorageMode.saved
    @State private var automaticHDR = UserDefaults.standard.object(forKey: PlaybackHDR.preferenceKey) as? Bool ?? true
    @State private var subtitleStyle = SubtitleStyle.saved
    @State private var autoOnlineSubtitle = OnlineSubtitlePrefs.autoMatchEnabled

    private var historyStore: PlaybackHistoryStore { .shared }

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("状态", value: auth.isLoggedIn ? auth.accountName : "未登录")
                Button {
                    copyLoginCookie()
                } label: {
                    Label("复制登录信息", systemImage: "doc.on.doc")
                }
                .disabled(!auth.isLoggedIn)
                Button {
                    importLoginCookieFromClipboard()
                } label: {
                    Label("从剪贴板导入登录信息", systemImage: "square.and.arrow.down")
                }
                Button(role: .destructive) {
                    confirmation = .logout
                } label: {
                    Text("退出登录")
                }
            } header: {
                Text("账号")
            } footer: {
                Text("登录信息可在 115-pan-local 与 98tang 等本机 App 之间通过剪贴板共用同一个 115 登录会话；等同于账号凭证，请勿发给他人。")
            }

            Section("登录诊断") {
                LabeledContent("Cookie", value: auth.cookieKeys.isEmpty ? "无" : auth.cookieKeys)
                LabeledContent("UID 后缀", value: auth.uidSuffix)
            }

            Section {
                NavigationLink {
                    PlaybackGestureSettingsView()
                } label: {
                    LabeledContent("播放手势", value: gestureStore.settings.summaryText)
                }
                Toggle("断点续播", isOn: $resumeEnabled)
            } header: {
                Text("播放器")
            } footer: {
                Text("手势设置与播放器实时共享（分区双击、长按倍速与上滑锁定、横滑灵敏度、左右滑亮度音量、双指捏合、竖屏防误触等）。")
            }

            Section {
                Picker("播完后的行为", selection: $playModeRaw) {
                    ForEach(PlaybackPlayMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
            } header: {
                Text("播放列表")
            } footer: {
                Text("默认关闭。队列只包含点开播放时已加载的视频，不会跨目录、跨搜索范围。顺序播放在列表末尾停止；列表循环会回到第一集；单集循环播完后重播当前集；随机播放每次随机挑另一集。")
            }

            Section {
                Picker("视频解码", selection: Binding(
                    get: { decoding },
                    set: { value in
                        decoding = value
                        VideoDecoding.saved = value
                    }
                )) {
                    ForEach(VideoDecoding.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                Picker("提前缓存", selection: Binding(
                    get: { readahead },
                    set: { value in
                        readahead = value
                        ReadaheadLevel.saved = value
                    }
                )) {
                    ForEach(ReadaheadLevel.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                Picker("缓存上限", selection: Binding(
                    get: { cacheStorageMode },
                    set: { value in
                        cacheStorageMode = value
                        CacheStorageMode.saved = value
                    }
                )) {
                    ForEach(CacheStorageMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                Toggle("自动 HDR", isOn: Binding(
                    get: { automaticHDR },
                    set: { value in
                        automaticHDR = value
                        UserDefaults.standard.set(value, forKey: PlaybackHDR.preferenceKey)
                    }
                ))
            } header: {
                Text("播放性能与画面")
            } footer: {
                Text("默认优先使用 VideoToolbox 硬解码；仅在花屏或兼容异常时切到软解码。提前缓存与缓存上限会在播放时生效（使用蜂窝流量时自动收敛为 1 分钟，退出播放后自动清理）。关闭自动 HDR 将强制映射为 SDR 输出。")
            }

            Section {
                Picker("字幕样式", selection: Binding(
                    get: { subtitleStyle },
                    set: { value in
                        subtitleStyle = value
                        SubtitleStyle.saved = value
                    }
                )) {
                    ForEach(SubtitleStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                Toggle("自动匹配在线字幕", isOn: Binding(
                    get: { autoOnlineSubtitle },
                    set: { value in
                        autoOnlineSubtitle = value
                        OnlineSubtitlePrefs.autoMatchEnabled = value
                    }
                ))
                Picker("跳过片头", selection: $skipIntro) {
                    ForEach([0, 15, 30, 45, 60, 90], id: \.self) { seconds in
                        Text(seconds == 0 ? "关闭" : "\(seconds) 秒").tag(seconds)
                    }
                }
                Picker("跳过片尾", selection: $skipOutro) {
                    ForEach([0, 15, 30, 45, 60, 90], id: \.self) { seconds in
                        Text(seconds == 0 ? "关闭" : "\(seconds) 秒").tag(seconds)
                    }
                }
            } header: {
                Text("字幕与跳过")
            } footer: {
                Text("字幕样式作用于纯文字字幕（ASS 特效字幕保留自带样式）。从片头开始播放时自动跳过设定秒数；播到距结尾设定秒数时，若开启连播将自动切下一集或单集重播，否则暂停在片尾（「定时关闭：本集结束」优先于跳过片尾）。")
            }

            Section {
                LabeledContent("本机记录", value: "\(historyStore.entries.count) 条")
                Button(role: .destructive) {
                    confirmation = .clearHistory
                } label: {
                    Label("清空播放历史", systemImage: "trash")
                }
                .disabled(historyStore.entries.isEmpty)
            } header: {
                Text("播放历史")
            } footer: {
                Text("只清除本机保存的播放记录和续播断点（当前账号），不会删除云盘里的任何文件，也不影响其他账号的历史。")
            }

            Section {
                ForEach(tests.indices, id: \.self) { index in
                    HStack {
                        Text(tests[index].0)
                        Spacer()
                        Text(tests[index].1 ? "通过" : "失败")
                            .foregroundStyle(tests[index].1 ? Color.green : Color.red)
                    }
                }
                Button("重新自检") { tests = Cipher115.selfTest() }
            } header: {
                Text("协议自检")
            } footer: {
                Text("校验 RSA / AES / LZ4 实现与 115 协议测试向量是否一致。")
            }

            Section {
                NavigationLink {
                    LogViewerView()
                } label: {
                    Label("日志查询", systemImage: "doc.text.magnifyingglass")
                }
            } header: {
                Text("调试")
            } footer: {
                Text("查看本次运行期间记录的诊断日志与 API 请求（只含脱敏元数据，不含 Cookie、请求体或完整直链），支持按关键词筛选、复制和分享。重启 App 后日志会清空。")
            }

            Section("关于") {
                LabeledContent("版本", value: version)
                LabeledContent("模式", value: "115 直连（无服务器）")
                Link("项目主页", destination: URL(string: "https://github.com/112179/115-pan-local")!)
            }
        }
        .navigationTitle("设置")
        .onAppear {
            if tests.isEmpty { tests = Cipher115.selfTest() }
            // 设置页显示的历史条数与 HPlayer 实时偏好先同步
            historyStore.reload()
            PlaybackPreferenceKeys.migrateIfNeeded()
            decoding = VideoDecoding.saved
            readahead = ReadaheadLevel.saved
            cacheStorageMode = CacheStorageMode.saved
            automaticHDR = UserDefaults.standard.object(forKey: PlaybackHDR.preferenceKey) as? Bool ?? true
            subtitleStyle = SubtitleStyle.saved
            autoOnlineSubtitle = OnlineSubtitlePrefs.autoMatchEnabled
        }
        .confirmationDialog("\(confirmationTitle)",
                            isPresented: Binding(get: { confirmation != nil },
                                                 set: { if !$0 { confirmation = nil } }),
                            titleVisibility: .visible,
                            presenting: confirmation) { action in
            switch action {
            case .logout:
                Button("退出登录", role: .destructive) { auth.logout() }
            case .clearHistory:
                Button("清空", role: .destructive) { historyStore.removeAll() }
            case .importCookie(let raw):
                Button("导入并替换账号", role: .destructive) { performImportCookie(raw) }
            }
            Button("取消", role: .cancel) { confirmation = nil }
        } message: { action in
            Text(confirmationMessage(for: action))
        }
        .alert("登录信息", isPresented: Binding(get: { cookieNotice != nil },
                                                set: { if !$0 { cookieNotice = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(cookieNotice ?? "")
        }
    }

    private func copyLoginCookie() {
        guard auth.isLoggedIn else { return }
        UIPasteboard.general.string = auth.cookie
        cookieNotice = "已复制登录信息。请到另一个 App 选择「从剪贴板导入登录信息」，导入后建议清空剪贴板。"
    }

    private func importLoginCookieFromClipboard() {
        let raw = UIPasteboard.general.string ?? ""
        guard let cleaned = AuthStore.cleanedCookie(from: raw) else {
            cookieNotice = "剪贴板里没有有效的 115 登录信息（需要 UID/CID/SEID/KID，且不能是 _A1_ 网页会话）。"
            return
        }
        if auth.isLoggedIn {
            confirmation = .importCookie(cleaned)
        } else {
            performImportCookie(cleaned)
        }
    }

    private func performImportCookie(_ raw: String) {
        if auth.importCookie(raw) {
            cookieNotice = "已导入登录信息并切换账号。"
        } else {
            cookieNotice = "导入失败：登录信息格式不正确。"
        }
    }

    private var confirmationTitle: String {
        switch confirmation {
        case .logout: return "确定要退出登录吗？"
        case .clearHistory: return "确定要清空播放历史吗？"
        case .importCookie: return "确定要导入登录信息吗？"
        case .none: return ""
        }
    }

    private func confirmationMessage(for action: SettingsConfirmation) -> String {
        switch action {
        case .logout:
            return "退出后会清除本机保存的登录态，需要重新用 115 App 扫码登录。"
        case .clearHistory:
            return "会删除当前账号在本机保存的全部播放记录与续播断点，无法恢复；不会删除云盘文件，也不影响其他账号。"
        case .importCookie:
            return "将替换当前已登录的 115 账号，并用导入的登录信息重新加载历史与缓存。"
        }
    }
}
