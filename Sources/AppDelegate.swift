import SwiftUI
import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.orientationLock
    }
}

/// 播放页横竖屏控制
///
/// 之前的问题：
/// 1. 只改 static 变量不刷新 VC，UIKit 不会重新查询方向 → 转屏按钮点了没反应
/// 2. 只对 window.rootViewController 调用 setNeedsUpdate → 全屏播放页是 present 出来的，
///    真正决定方向的是最上层 VC，刷错了对象
/// 3. 在播放页 dismiss 的同时强转竖屏 → 退出动画期间布局错乱
/// 4. requestGeometryUpdate 偶发失败（旋转动画未结束 / 场景刚激活）后只 print 不重试 → 点了没反应
/// 5. 旋转动画期间连点，目标方向按「当前界面方向」计算会来回错乱 → 需要短时间防抖
@MainActor
enum PlayerOrientation {
    /// 上一次 toggle 请求的时间，用于连点防抖
    private static var lastToggleAt = Date.distantPast
    /// 当前这轮方向请求的代号：每次 apply 递增，之前挂起的重试发现代号变了就直接作废
    private static var generation = 0
    /// 已经为哪一次 attempt 安排过重试（错误回调 + 0.5 秒核对只算一次重试）
    private static var retriedAttempt = -1
    /// 挂起的重试任务
    private static var retryTask: Task<Void, Never>?

    static func allowAll() {
        apply(.allButUpsideDown, force: false)
    }

    static func lockPortrait() {
        apply(.portrait, force: true)
    }

    /// 切换横竖屏。
    /// - Parameter currentlyLandscape: 调用方画面的实际横屏状态（播放页传 `size.width > size.height`）；
    ///   不传时回退到场景当前的界面方向。
    static func toggle(currentlyLandscape: Bool? = nil) {
        guard let scene = currentScene() else { return }
        // 旋转动画期间连点会让目标方向错乱，0.45 秒内只认第一次
        let now = Date()
        guard now.timeIntervalSince(lastToggleAt) > 0.45 else { return }
        lastToggleAt = now

        let landscape = currentlyLandscape ?? interfaceOrientation(of: scene).isLandscape
        let target: UIInterfaceOrientationMask = landscape ? .portrait : .landscapeRight
        apply(target, force: true)
    }

    /// 进入播放页时，让界面跟上设备物理方向（手机已经横着拿的情况）
    static func matchDevice() {
        guard let scene = currentScene() else { return }
        let device = UIDevice.current.orientation
        let interface = interfaceOrientation(of: scene)

        if device.isLandscape, !interface.isLandscape {
            let mask: UIInterfaceOrientationMask = device == .landscapeLeft ? .landscapeLeft : .landscapeRight
            apply(mask, force: true)
        } else if device.isPortrait, interface.isLandscape {
            apply(.portrait, force: true)
        }
    }

    static var isLandscape: Bool {
        guard let scene = currentScene() else { return false }
        return interfaceOrientation(of: scene).isLandscape
    }

    static func apply(_ mask: UIInterfaceOrientationMask, force: Bool) {
        AppDelegate.orientationLock = mask
        // 新请求作废之前挂起的重试（例如退出播放页强转竖屏后，旧的横屏重试不能再把页面转回去）
        generation += 1
        let token = generation
        retriedAttempt = -1
        retryTask?.cancel()
        retryTask = nil

        guard let scene = currentScene() else { return }

        // 先让整条 VC 链重新查询 supportedInterfaceOrientations
        refreshControllers(in: scene)

        guard force else { return }
        requestOrientation(mask, token: token, attempt: 0)

        // requestGeometryUpdate 之后 iOS 会重建布局，再刷新一次避免残留
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard token == generation, let scene = currentScene() else { return }
            refreshControllers(in: scene)
        }
    }

    /// 发起第 `attempt` 次方向请求；失败或 0.5 秒后方向仍不符就延迟 0.25 秒重试，最多 2 次
    private static func requestOrientation(_ mask: UIInterfaceOrientationMask,
                                           token: Int,
                                           attempt: Int) {
        guard let scene = currentScene() else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            guard error != nil else { return }
            print("orientation update failed, retrying: \(error)")
            // 回调可能不在主线程，回到主线程再判断
            Task { @MainActor in
                retryOrientation(mask, token: token, attempt: attempt)
            }
        }
        // 回调不一定触发（方向变更被系统吞掉时），0.5 秒后按实际方向核对一次
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard token == generation else { return }
            guard !isSatisfied(mask) else { return }
            retryOrientation(mask, token: token, attempt: attempt)
        }
    }

    private static func retryOrientation(_ mask: UIInterfaceOrientationMask,
                                         token: Int,
                                         attempt: Int) {
        guard token == generation else { return }
        guard retriedAttempt != attempt else { return }
        retriedAttempt = attempt
        guard attempt < 2 else { return }

        // 重试前再刷一次控制器，方向锁保持目标 mask 不变
        AppDelegate.orientationLock = mask
        if let scene = currentScene() { refreshControllers(in: scene) }

        retryTask?.cancel()
        retryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, token == generation else { return }
            requestOrientation(mask, token: token, attempt: attempt + 1)
        }
    }

    /// 当前界面方向是否已经落在目标 mask 里
    private static func isSatisfied(_ mask: UIInterfaceOrientationMask) -> Bool {
        let orientation = currentScene().map { interfaceOrientation(of: $0) } ?? .portrait
        switch orientation {
        case .landscapeLeft, .landscapeRight:
            return mask.contains(.landscape)
        default:
            return mask.contains(.portrait)
        }
    }

    /// 画面实际方向用 effectiveGeometry（iOS 16+）：旋转动画未结束时 interfaceOrientation 可能还是旧值
    private static func interfaceOrientation(of scene: UIWindowScene) -> UIInterfaceOrientation {
        scene.effectiveGeometry.interfaceOrientation
    }

    private static func refreshControllers(in scene: UIWindowScene) {
        for window in scene.windows {
            var controller = window.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                if let nav = current as? UINavigationController,
                   let top = nav.topViewController {
                    top.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
                if let tab = current as? UITabBarController,
                   let selected = tab.selectedViewController {
                    selected.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
                controller = current.presentedViewController
            }
        }
    }

    private static func currentScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}
