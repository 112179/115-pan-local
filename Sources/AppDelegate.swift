import SwiftUI
import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// 主窗口始终锁定竖屏；播放器窗口的方向统一由 PlayerWindow.allowedOrientations（PlayerWindowController）决定。
    static let orientationLock: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if let player = window as? PlayerWindow {
            return player.allowedOrientations
        }
        if window == nil,
           let player = PlayerWindowController.shared.window ?? PlayerWindowController.shared.exitingWindow {
            return player.allowedOrientations
        }
        return AppDelegate.orientationLock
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
