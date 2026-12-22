import SwiftUI

@main
struct Pan115LocalApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var auth = AuthStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(auth)
                .tint(.blue)
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var auth: AuthStore
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if auth.cookie.isEmpty {
                QRLoginView()
            } else {
                MainView()
            }
        }
        .statusBarHidden(false)
        // 启动即预热播放引擎（创建单例 + 预编译杜比视界双层管线），不把一次性开销留在起播路径上
        .task { await AetherPlayerViewController.prewarm() }
        // MCP 调试服务（默认关闭）：按设置同步开关；回到前台时如果 listener 被系统回收就重启
        .onAppear { MCPDebugServer.shared.syncWithSetting() }
        .onChange(of: scenePhase) { _, phase in
            MCPDebugServer.shared.scenePhaseChanged(phase)
        }
    }
}

struct MainView: View {
    @EnvironmentObject private var auth: AuthStore

    var body: some View {
        TabView {
            NavigationStack {
                BrowserList(cid: "0", name: "115 云盘")
                    .navigationTitle("115 云盘")
                    .navigationDestination(for: DirRoute.self) { route in
                        BrowserList(cid: route.id, name: route.name)
                            .navigationTitle(route.name)
                    }
            }
            .tabItem { Label("云盘", systemImage: "cloud") }

            NavigationStack {
                TasksView()
            }
            .tabItem { Label("任务", systemImage: "arrow.down.circle") }

            NavigationStack {
                SettingsView()
            }
            .tabItem { Label("设置", systemImage: "gearshape") }
        }
    }
}
