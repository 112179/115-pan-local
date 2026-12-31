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

/// 伪横屏可观察状态：仅当系统/宿主拒绝真实转屏（UISceneErrorDomain Code=101/100 且 KVC 无效）时激活。
@MainActor
final class PlayerOrientationState: ObservableObject {
    static let shared = PlayerOrientationState()

    @Published private(set) var isPseudoLandscape = false
    /// +90° 对应 UIInterfaceOrientation.landscapeRight（顶部/灵动岛在左，Home 条在右）
    @Published private(set) var pseudoAngle: Double = 90

    func enterPseudoLandscape(angle: Double = 90) {
        pseudoAngle = angle
        if !isPseudoLandscape { isPseudoLandscape = true }
    }

    func exitPseudoLandscape() {
        if isPseudoLandscape { isPseudoLandscape = false }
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
/// 6. 宿主窗口模式拒绝转屏（UISceneErrorDomain Code=101/100）时盲目重试 3 次 → 现改为短路重试 + KVC 探测（300ms）+ 伪横屏兜底
@MainActor
enum PlayerOrientation {
    /// 上一次 toggle 请求的时间，用于连点防抖
    private static var lastToggleAt = Date.distantPast
    /// 当前这轮方向请求的代号：每次 apply 递增，之前挂起的重试发现代号变了就直接作废
    private static var generation = 0
    /// 已经为哪一次 attempt 安排过重试（错误回调 + 0.5 秒核对只算一次重试）
    private static var retriedAttempt = -1
    /// 挂起的重试或 KVC 探测任务
    private static var retryTask: Task<Void, Never>?
    /// 挂起的 0.5 秒方向核对任务
    private static var checkTask: Task<Void, Never>?
    /// 当前生命周期内已确认「101/100 且 KVC 无效」的场景，后续 toggle 0ms 直达伪横屏
    private static var deniedSceneID: ObjectIdentifier?
    /// 当前会话是否执行过 UIDevice KVC，退出时成对复位为竖屏
    private static var usedKVCInSession = false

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

    /// 供 PlaybackControlsView 在真实横屏生效时调用，杜绝 90°+90° 双重旋转
    static func clearPseudoLandscapeIfNeeded() {
        guard PlayerOrientationState.shared.isPseudoLandscape else { return }
        DebugLog.shared.recordOrientation("pseudo", "cleared (real landscape active)")
        PlayerOrientationState.shared.exitPseudoLandscape()
    }

    /// 播放页彻底消失（onDisappear）时调用：复位伪横屏、方向锁与 KVC
    static func resetOnExit(forcePortrait: Bool) {
        PlayerOrientationState.shared.exitPseudoLandscape()
        if usedKVCInSession {
            usedKVCInSession = false
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
        apply(.portrait, force: forcePortrait)
    }

    /// 切换横竖屏。
    /// - Parameter currentlyLandscape: 调用方画面的实际横屏状态（播放页传 `size.width > size.height`）；
    ///   不传时回退到场景当前的界面方向（或伪横屏状态）。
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

        let state = PlayerOrientationState.shared
        let sceneIsLandscape = interfaceOrientation(of: scene).isLandscape
        let landscape = currentlyLandscape ?? (sceneIsLandscape || state.isPseudoLandscape)
        let target: UIInterfaceOrientationMask = landscape ? .portrait : .landscapeRight

        // 1) 当前已是伪横屏且目标为竖屏 → 0ms 直接退出伪横屏，不再调 requestGeometryUpdate
        if landscape, state.isPseudoLandscape, !sceneIsLandscape {
            DebugLog.shared.recordOrientation("pseudo", "exit (user toggle)")
            state.exitPseudoLandscape()
            apply(.allButUpsideDown, force: false)
            return
        }

        // 2) 当前 scene 已缓存为 101 拒绝且 KVC 无效 → 0ms 直接进入伪横屏
        if !landscape, deniedSceneID == ObjectIdentifier(scene) {
            generation += 1
            retriedAttempt = -1
            retryTask?.cancel()
            retryTask = nil
            checkTask?.cancel()
            checkTask = nil
            let angle = preferredPseudoAngle()
            DebugLog.shared.recordOrientation("pseudo", "enter angle=\(Int(angle)) (cached err101)")
            state.enterPseudoLandscape(angle: angle)
            return
        }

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
        checkTask?.cancel()
        checkTask = nil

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
            let description = nsError.localizedDescription
            print("orientation update failed, retrying: \(domain) (\(code)): \(description)")
            // 回调可能不在主线程，回到主线程再判断（仅传递 Sendable 基础值）
            Task { @MainActor in
                handleGeometryError(
                    domain: domain,
                    code: code,
                    description: description,
                    mask: mask,
                    token: token,
                    attempt: attempt
                )
            }
        }
        // 回调不一定触发（方向变更被系统吞掉时），0.5 秒后按实际方向核对一次
        checkTask?.cancel()
        checkTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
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

    /// 识别 UISceneErrorDomain Code=101 / 100，短路无效重试并推进 Tier 2 (KVC) → Tier 3 (伪横屏)
    private static func handleGeometryError(domain: String,
                                            code: Int,
                                            description: String,
                                            mask: UIInterfaceOrientationMask,
                                            token: Int,
                                            attempt: Int) {
        let isWindowingDenied = (domain == UISceneErrorDomain) && (code == 101 || code == 100)
        DebugLog.shared.recordOrientation(
            "error",
            "target=\(maskName(mask)) attempt=\(attempt) domain=\(domain) code=\(code) \(description.prefix(80))"
        )
        guard token == generation else { return }
        guard isWindowingDenied else {
            retryOrientation(mask, token: token, attempt: attempt)
            return
        }
        guard let scene = currentScene() else { return }

        logSceneDiagnostics(scene)
        // 仅在请求横屏时触发 KVC + 伪横屏降级；请求竖屏且收到 101/100 时同样短路无效重试
        let wantLandscape = !mask.contains(.portrait)
        guard wantLandscape else {
            retriedAttempt = attempt
            checkTask?.cancel()
            checkTask = nil
            retryTask?.cancel()
            retryTask = nil
            return
        }
        guard retriedAttempt != attempt else { return }
        guard !isSatisfied(mask) else { return }

        // 标记已接管本轮，取消 500ms 常规核对与挂起重试，避免冲突
        retriedAttempt = attempt
        checkTask?.cancel()
        checkTask = nil
        retryTask?.cancel()
        retryTask = nil
        attemptKVCFallbackThenPseudo(mask: mask, scene: scene, token: token)
    }

    /// Tier 2 → Tier 3：立即执行一次私有 KVC + 全窗 VC 刷新；300ms 后若仍未横屏，自动降级伪横屏
    private static func attemptKVCFallbackThenPseudo(mask: UIInterfaceOrientationMask,
                                                     scene: UIWindowScene,
                                                     token: Int) {
        let rawTarget: Int = (mask == .landscapeLeft)
            ? UIInterfaceOrientation.landscapeLeft.rawValue
            : UIInterfaceOrientation.landscapeRight.rawValue
        let sceneID = ObjectIdentifier(scene)
        AppDelegate.orientationLock = mask
        refreshControllers(in: scene)

        usedKVCInSession = true
        UIDevice.current.setValue(UIDeviceOrientation.unknown.rawValue, forKey: "orientation")
        UIDevice.current.setValue(rawTarget, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
        DebugLog.shared.recordOrientation("kvc", "sent raw=\(rawTarget) target=\(maskName(mask))")

        retryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, token == generation else { return }
            if isSatisfied(mask) {
                DebugLog.shared.recordOrientation("kvc", "satisfied → real landscape")
                return
            }
            // KVC 在当前窗口模式同样无效：缓存本 Scene、复位 KVC 与方向锁，立即切入伪横屏
            deniedSceneID = sceneID
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
            usedKVCInSession = false
            AppDelegate.orientationLock = .allButUpsideDown

            let angle = preferredPseudoAngle()
            DebugLog.shared.recordOrientation("pseudo", "enter angle=\(Int(angle)) (err101+kvc_failed)")
            PlayerOrientationState.shared.enterPseudoLandscape(angle: angle)
        }
    }

    private static func preferredPseudoAngle() -> Double {
        // 设备若正往右边横放（充电口在左），逆时针旋转 -90°；默认 +90°（landscapeRight）
        UIDevice.current.orientation == .landscapeRight ? -90 : 90
    }

    private static func logSceneDiagnostics(_ scene: UIWindowScene) {
        let screen = scene.screen.bounds.size
        let keyWin = scene.windows.first { $0.isKeyWindow } ?? scene.windows.first
        let winSize = keyWin?.bounds.size ?? .zero
        let isFull = abs(winSize.width - screen.width) < 2 && abs(winSize.height - screen.height) < 2
        let summary = "cls=\(type(of: scene)) role=\(scene.session.role.rawValue) state=\(scene.activationState.rawValue) ori=\(scene.effectiveGeometry.interfaceOrientation.rawValue) screen=\(Int(screen.width))x\(Int(screen.height)) win=\(Int(winSize.width))x\(Int(winSize.height)) full=\(isFull) wins=\(scene.windows.count) container=\(RuntimeEnvironment.isContainer)"
        DebugLog.shared.recordOrientation("scene", summary)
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
