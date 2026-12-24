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

    var body: some View {
        Group {
            if auth.cookie.isEmpty {
                QRLoginView()
            } else {
                MainView()
            }
        }
        .statusBarHidden(false)
        // 启动即预热播放引擎（创建单例 + 预编译杜比视界双层管线），不把一次性开销留在起播路径上。
        // 容器里 dyld / Metal 初始化更重，延迟到首次进入播放页前执行，避免拖慢启动与首屏。
        .task {
            guard auth.isLoggedIn else { return }
            // 容器里 dyld / Metal 初始化更重，延迟到启动首屏稳定后再预热；
            // 未登录时不预热，避免白占引擎内存。
            if RuntimeEnvironment.isContainer {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            } else {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            await AetherPlayerViewController.prewarm()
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
