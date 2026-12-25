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

    @AppStorage("player.longPress") private var longPress = "speed2"
    @AppStorage("player.doubleTap") private var doubleTap = 10
    @AppStorage("player.dragSpan") private var dragSpan = 180
    @AppStorage("player.autoHide") private var autoHide = 4
    @AppStorage("player.resume") private var resumeEnabled = true
    @AppStorage("player.promptStart") private var promptStart = true
    @AppStorage("player.vodSegment") private var vodSegment = 2.0
    @AppStorage("player.hardware") private var hardware = true
    /// 播放模式（关闭 / 顺序 / 列表循环 / 单集循环 / 随机）
    @AppStorage("player.playMode") private var playModeRaw = PlaybackPlayMode.off.rawValue
    /// 字幕字号缩放（持久化，播放器和播放选项面板共用）
    @AppStorage("player.subtitleScale") private var subtitleScale = 1.0
    /// 自动跳过片头 / 片尾的秒数（0 = 关闭）
    @AppStorage("player.skipIntro") private var skipIntro = 0
    @AppStorage("player.skipOutro") private var skipOutro = 0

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
                Picker("长按画面", selection: $longPress) {
                    Text("2× 倍速").tag("speed2")
                    Text("3× 倍速").tag("speed3")
                    Text("关闭").tag("none")
                }
                Picker("双击快进 / 快退", selection: $doubleTap) {
                    Text("5 秒").tag(5)
                    Text("10 秒").tag(10)
                    Text("15 秒").tag(15)
                    Text("30 秒").tag(30)
                }
                Picker("全屏拖动进度", selection: $dragSpan) {
                    Text("90 秒").tag(90)
                    Text("180 秒").tag(180)
                    Text("300 秒").tag(300)
                }
                Picker("控制条自动隐藏", selection: $autoHide) {
                    Text("2 秒").tag(2)
                    Text("4 秒").tag(4)
                    Text("8 秒").tag(8)
                    Text("不隐藏").tag(0)
                }
            } header: {
                Text("播放器")
            } footer: {
                Text("手势：单击画面显示/隐藏控制条；双击左/右半屏快退/快进；横向拖动进度条区域调进度（全屏拖动幅度见上）；长按画面临时加速、松手恢复；纵向拖动左半屏调亮度、右半屏调音量。")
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
                Toggle("断点续播", isOn: $resumeEnabled)
                Toggle("快速起播", isOn: $promptStart)
                Picker("首段切片", selection: $vodSegment) {
                    Text("1 秒").tag(1.0)
                    Text("2 秒").tag(2.0)
                    Text("4 秒").tag(4.0)
                }
                Toggle("硬件解码", isOn: $hardware)
            } header: {
                Text("播放性能")
            } footer: {
                Text("快速起播：缓冲到约 1.5 秒且网速足够时立即开始，不等系统自己评估链路。首段切片越短，起播和拖动响应越快，但请求数更多。关闭硬件解码会强制软件解码，仅在遇到花屏时使用，更耗电。以上设置在下一次打开播放页时生效。")
            }

            Section {
                Picker("字幕字号", selection: $subtitleScale) {
                    Text("小").tag(0.85)
                    Text("标准").tag(1.0)
                    Text("大").tag(1.2)
                    Text("特大").tag(1.4)
                }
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
                Text("从片头开始播放时自动跳到设定的片头秒数；播到距结尾设定秒数时直接跳到结尾（续播和手动拖动不受影响）。")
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
            // 设置页显示的历史条数先同步当前账号
            historyStore.reload()
            PlaybackPreferenceKeys.migrateIfNeeded()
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
