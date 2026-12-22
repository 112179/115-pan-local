import SwiftUI
import UIKit

private enum SettingsConfirmation {
    case logout
    case clearHistory
}

struct SettingsView: View {
    @EnvironmentObject private var auth: AuthStore

    @State private var tests: [(String, Bool)] = []
    @State private var confirmation: SettingsConfirmation?
    @State private var historyError: String?

    @AppStorage("player.longPress") private var longPress = "speed2"
    @AppStorage("player.doubleTap") private var doubleTap = 10
    @AppStorage("player.dragSpan") private var dragSpan = 180
    @AppStorage("player.autoHide") private var autoHide = 4
    @AppStorage("player.resume") private var resumeEnabled = true
    @AppStorage("player.promptStart") private var promptStart = true
    @AppStorage("player.vodSegment") private var vodSegment = 2.0
    @AppStorage("player.hardware") private var hardware = true
    /// 自动连播（默认关闭）：只有开启后，当前目录队列播完才会自动切到下一项
    @AppStorage("player.autoNext") private var autoNext = false
    /// MCP 调试服务（默认关闭）：开启后在本机回环地址起一个只给本机调试用的 MCP 服务器
    @AppStorage("debug.mcpEnabled") private var mcpEnabled = false
    @StateObject private var mcpServer = MCPDebugServer.shared

    private var historyStore: PlaybackHistoryStore { .shared }

    private var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v) (\(b))"
    }

    var body: some View {
        Form {
            Section("账号") {
                LabeledContent("状态", value: auth.isLoggedIn ? auth.accountName : "未登录")
                Button(role: .destructive) {
                    confirmation = .logout
                } label: {
                    Text("退出登录")
                }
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
                Toggle("播完自动下一集", isOn: $autoNext)
            } header: {
                Text("播放列表")
            } footer: {
                Text("默认关闭。开启后，从当前目录加载的视频播完会自动切到列表里的下一个视频；队列只包含点开播放时已加载的视频，不会跨目录、跨搜索范围或越过列表末尾，播到最后一项即停止。")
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
                Toggle("MCP 调试服务", isOn: $mcpEnabled)
                if mcpEnabled {
                    LabeledContent("地址", value: mcpServer.endpoint)
                    LabeledContent("状态", value: mcpServer.statusText)
                    Button {
                        UIPasteboard.general.string = mcpServer.endpoint
                    } label: {
                        Label("复制地址", systemImage: "doc.on.doc")
                    }
                }
            } header: {
                Text("调试")
            } footer: {
                Text("仅监听本机 127.0.0.1，默认关闭。提供只读诊断（日志 / API 事件 / 任务原始字段 / 播放器起播阶段 / 横屏事件）与写入工具（切换播放设置、清缓存、触发任务刷新）。仅在 App 前台及退到后台后约 30 秒内可访问，用完请关闭。")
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
            MCPDebugServer.shared.syncWithSetting()
        }
        .onChange(of: mcpEnabled) { _, enabled in
            MCPDebugServer.shared.setEnabled(enabled)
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
            }
            Button("取消", role: .cancel) { confirmation = nil }
        } message: { action in
            Text(confirmationMessage(for: action))
        }
    }

    private var confirmationTitle: String {
        switch confirmation {
        case .logout: return "确定要退出登录吗？"
        case .clearHistory: return "确定要清空播放历史吗？"
        case .none: return ""
        }
    }

    private func confirmationMessage(for action: SettingsConfirmation) -> String {
        switch action {
        case .logout:
            return "退出后会清除本机保存的登录态，需要重新用 115 App 扫码登录。"
        case .clearHistory:
            return "会删除当前账号在本机保存的全部播放记录与续播断点，无法恢复；不会删除云盘文件，也不影响其他账号。"
        }
    }
}
