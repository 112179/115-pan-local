import SwiftUI
import UIKit

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.orientationLock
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

    /// 播放页横竖屏按钮直连入口（与 v1.10.9 `toggle` 共享同一防抖与 `apply` 链路）
    static func setLandscape(_ landscape: Bool) {
        toggle(currentlyLandscape: !landscape)
    }

    /// 切换横竖屏。
    /// - Parameter currentlyLandscape: 调用方画面的实际横屏状态（播放页传 `size.width > size.height`）；
    ///   不传时回退到场景当前的界面方向。
    static func toggle(currentlyLandscape: Bool? = nil) {
        guard let scene = currentScene() else {
            DebugLog.shared.recordOrientation("toggle", "no scene → ignored")
            return
        }
        // 旋转动画期间连点会让目标方向错乱，0.45 秒内只认第一次
        let now = Date()
        guard now.timeIntervalSince(lastToggleAt) > 0.45 else {
            let gap = Int(now.timeIntervalSince(lastToggleAt) * 1000)
            DebugLog.shared.recordOrientation("toggle", "debounced (last \(gap)ms ago) → ignored")
            return
        }
        lastToggleAt = now

        let landscape = currentlyLandscape ?? interfaceOrientation(of: scene).isLandscape
        let target: UIInterfaceOrientationMask = landscape ? .portrait : .landscapeRight
        DebugLog.shared.recordOrientation("toggle", "currentlyLandscape=\(landscape) → target=\(maskName(target))")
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

    /// 调试用：把方向 mask 写成可读名字（portrait / landscapeRight / allButUpsideDown …）
    private static func maskName(_ mask: UIInterfaceOrientationMask) -> String {
        switch mask {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portraitUpsideDown"
        case .landscapeLeft: return "landscapeLeft"
        case .landscapeRight: return "landscapeRight"
        case .landscape: return "landscape"
        case .allButUpsideDown: return "allButUpsideDown"
        case .all: return "all"
        default: return "mask(\(mask.rawValue))"
        }
    }

    static func apply(_ mask: UIInterfaceOrientationMask, force: Bool) {
        DebugLog.shared.recordOrientation("apply", "target=\(maskName(mask)) force=\(force)")
        AppDelegate.orientationLock = mask
        // 新请求作废之前挂起的重试（例如退出播放页强转竖屏后，旧的横屏重试不能再把页面转回去）
        generation += 1
        let token = generation
        retriedAttempt = -1
        retryTask?.cancel()
        retryTask = nil

        guard let scene = currentScene() else {
            DebugLog.shared.recordOrientation("apply", "target=\(maskName(mask)) force=\(force) no scene → aborted")
            return
        }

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
        DebugLog.shared.recordOrientation("request", "target=\(maskName(mask)) attempt=\(attempt) token=\(token)")
        guard let scene = currentScene() else {
            DebugLog.shared.recordOrientation("request", "target=\(maskName(mask)) attempt=\(attempt) no scene → skipped")
            return
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            let nsError = error as NSError
            let domain = nsError.domain
            let code = nsError.code
            // 用字符串字面量匹配，避免引入非弱外部符号 _UISceneErrorDomain
            let isWindowingDenied = (domain == "UISceneErrorDomain") && (code == 101 || code == 100)
            let message = String(describing: error)
            if isWindowingDenied {
                print("orientation update denied (\(domain) code=\(code)), skipping retry")
            } else {
                print("orientation update failed, retrying: \(message)")
            }
            // 回调可能不在主线程，回到主线程再判断（仅传递 Sendable 基础值）
            Task { @MainActor in
                if isWindowingDenied {
                    DebugLog.shared.recordOrientation(
                        "error101",
                        "target=\(maskName(mask)) attempt=\(attempt) code=\(code) 当前窗口模式禁止 requestGeometryUpdate；此模式下无法真实横屏，请使用 Gnoix 经典单开或物理旋转"
                    )
                    // 标记本轮已处理并取消挂起重试，避免 0.5 秒核对任务继续空转重试
                    guard token == generation else { return }
                    retriedAttempt = attempt
                    retryTask?.cancel()
                    retryTask = nil
                    return
                }
                DebugLog.shared.recordOrientation("error", "target=\(maskName(mask)) attempt=\(attempt) \(message.prefix(120))")
                retryOrientation(mask, token: token, attempt: attempt)
            }
        }
        // 回调不一定触发（方向变更被系统吞掉时），0.5 秒后按实际方向核对一次
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard token == generation else {
                DebugLog.shared.recordOrientation("check", "target=\(maskName(mask)) attempt=\(attempt) stale (generation changed) → ignored")
                return
            }
            guard !isSatisfied(mask) else {
                DebugLog.shared.recordOrientation("check", "target=\(maskName(mask)) attempt=\(attempt) satisfied")
                return
            }
            DebugLog.shared.recordOrientation("check", "target=\(maskName(mask)) attempt=\(attempt) not satisfied → retry")
            retryOrientation(mask, token: token, attempt: attempt)
        }
    }

    private static func retryOrientation(_ mask: UIInterfaceOrientationMask,
                                         token: Int,
                                         attempt: Int) {
        guard token == generation else {
            DebugLog.shared.recordOrientation("retry", "target=\(maskName(mask)) attempt=\(attempt) stale token → ignored")
            return
        }
        guard retriedAttempt != attempt else {
            DebugLog.shared.recordOrientation("retry", "target=\(maskName(mask)) attempt=\(attempt) already retried → ignored")
            return
        }
        retriedAttempt = attempt
        guard attempt < 2 else {
            DebugLog.shared.recordOrientation("retry", "target=\(maskName(mask)) attempt=\(attempt) giving up (max 2 retries)")
            return
        }
        DebugLog.shared.recordOrientation("retry", "target=\(maskName(mask)) scheduling attempt=\(attempt + 1) in 250ms")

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
            return !mask.intersection(.landscape).isEmpty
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
