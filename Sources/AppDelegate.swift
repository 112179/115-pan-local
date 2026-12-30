import SwiftUI
import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// 平时锁定竖屏；播放期间由 PlayerWindowController 动态同步为目标方向掩码。
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        let answer: UIInterfaceOrientationMask
        if let player = window as? PlayerWindow {
            answer = player.allowedOrientations
        } else if let active = PlayerWindowController.shared.window ?? PlayerWindowController.shared.exitingWindow {
            // 关键双保险：在 Gnoix 容器或 iOS 18.5 场景仲裁传入主窗/宿主窗/nil 时，
            // 统一返回当前活跃播放器窗口的允许方向，防止非 PlayerWindow 窗口返回 .portrait 导致交集为空。
            answer = active.allowedOrientations
        } else {
            answer = AppDelegate.orientationLock
        }
        PlayerWindowController.shared.logOrientationQuery(window: window, answer: answer)
        return answer
    }

    /// Gnoix 经典单开模式会把 `gnoix://open-url` 带来的链接通过 application:openURL:options: 投递进来
    /// （系统安装的 App 则走 SwiftUI 的 onOpenURL），这里统一交给 DeepLinkRouter。
    func application(_ app: UIApplication,
                     open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        if let links = DeepLink.addLinks(from: url) {
            DeepLinkRouter.shared.submit(seed: links)
            return true
        }
        return false
    }
}
