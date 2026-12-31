import Combine
import SwiftUI
import UIKit

/// 纯状态对象（零 SwiftUI 视图修饰符，零新增外部符号）：
/// 仅在系统/宿主拒绝真实转屏（"UISceneErrorDomain" Code=101/100 且 KVC 无效）时激活 UIKit 容器旋转。
@MainActor
final class PlayerOrientationState: ObservableObject {
    static let shared = PlayerOrientationState()

    /// 0 = 正常（不旋转）；+.pi/2 = landscapeRight（灵动岛在左）；-.pi/2 = landscapeLeft
    @Published private(set) var pseudoAngle: CGFloat = 0
    /// 由 PlayerRotatableContainerViewController 从未旋转容器安全区精确映射而来
    @Published var pseudoSafeAreaInsets: EdgeInsets = EdgeInsets()
    /// 同步给外层 fullScreenCover 宿主的系统状态栏 / 底边手势 / Home 指示条控制
    @Published var isFullscreenChrome: Bool = false
    @Published var hidesSystemOverlays: Bool = false

    var isPseudoLandscape: Bool { abs(pseudoAngle) > 0.01 }

    func enterPseudoLandscape(radians: CGFloat = .pi / 2) {
        if abs(pseudoAngle - radians) > 0.01 {
            pseudoAngle = radians
        }
    }

    func exitPseudoLandscape() {
        if abs(pseudoAngle) > 0.01 {
            pseudoAngle = 0
        }
        if pseudoSafeAreaInsets != EdgeInsets() {
            pseudoSafeAreaInsets = EdgeInsets()
        }
    }
}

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
    /// 挂起的重试或 KVC 探测任务
    private static var retryTask: Task<Void, Never>?
    /// 挂起的 500ms 实际方向核对任务
    private static var checkTask: Task<Void, Never>?
    /// 当前 scene 生命周期内已确认「101/100 且 KVC 无效」的场景，后续切全屏 0ms 直达 UIKit 容器旋转
    private static var deniedSceneID: ObjectIdentifier?
    /// 当前播放会话是否发过 KVC 方向设置，退场时成对复位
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

    static func preferredLandscapeMask() -> UIInterfaceOrientationMask {
        UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight
    }

    static func preferredPseudoAngle() -> CGFloat {
        UIDevice.current.orientation == .landscapeRight ? -.pi / 2 : .pi / 2
    }

    static func clearPseudoLandscapeIfNeeded() {
        guard PlayerOrientationState.shared.isPseudoLandscape else { return }
        DebugLog.shared.recordOrientation("pseudo", "cleared (real landscape active)")
        PlayerOrientationState.shared.exitPseudoLandscape()
    }

    /// 退出播放页（onDisappear）彻底复位：退出 UIKit 旋转 + 复位 KVC + 锁回竖屏
    static func resetOnExit(forcePortrait: Bool) {
        PlayerOrientationState.shared.exitPseudoLandscape()
        PlayerOrientationState.shared.isFullscreenChrome = false
        PlayerOrientationState.shared.hidesSystemOverlays = false
        if usedKVCInSession {
            usedKVCInSession = false
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
        apply(.portrait, force: forcePortrait)
    }

    /// 进入播放页完成模态转场后的自动横屏入口（不触发手动防抖）
    static func enterInitialLandscapeIfNeeded() {
        guard let scene = currentScene() else { return }
        let state = PlayerOrientationState.shared
        if interfaceOrientation(of: scene).isLandscape || state.isPseudoLandscape { return }
        if deniedSceneID == ObjectIdentifier(scene) {
            let angle = preferredPseudoAngle()
            DebugLog.shared.recordOrientation("pseudo", "auto-enter angle=\(Int(angle * 180 / .pi)) (cached err101)")
            state.enterPseudoLandscape(radians: angle)
            return
        }
        apply(preferredLandscapeMask(), force: true)
    }

    /// 切换横竖屏。
    /// - Parameter currentlyLandscape: 调用方画面的实际横屏状态（播放页传 `size.width > size.height`）；
    ///   不传时回退到场景当前的界面方向（或伪横屏态）。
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

        // 1) 当前处于 UIKit 伪横屏且点击退回竖屏 → 0ms 退出旋转，不发 requestGeometryUpdate
        if landscape, state.isPseudoLandscape, !sceneIsLandscape {
            DebugLog.shared.recordOrientation("pseudo", "exit (user toggle)")
            state.exitPseudoLandscape()
            apply(.allButUpsideDown, force: false)
            return
        }

        // 2) 当前 scene 已确认 101+KVC 无效且点击进全屏 → 0ms 进入 UIKit 旋转
        if !landscape, deniedSceneID == ObjectIdentifier(scene) {
            generation += 1
            retriedAttempt = -1
            retryTask?.cancel(); retryTask = nil
            checkTask?.cancel(); checkTask = nil
            let angle = preferredPseudoAngle()
            DebugLog.shared.recordOrientation("pseudo", "enter angle=\(Int(angle * 180 / .pi)) (cached err101)")
            state.enterPseudoLandscape(radians: angle)
            return
        }

        let target: UIInterfaceOrientationMask = landscape ? .portrait : preferredLandscapeMask()
        DebugLog.shared.recordOrientation("toggle", "currentlyLandscape=\(landscape) → target=\(maskName(target))")
        apply(target, force: true)
    }

    /// 进入播放页时，让界面跟上设备物理方向（手机已经横着拿的情况）
    static func matchDevice() {
        guard let scene = currentScene() else { return }
        let device = UIDevice.current.orientation
        let interface = interfaceOrientation(of: scene)

        if device.isLandscape, !interface.isLandscape {
            if deniedSceneID == ObjectIdentifier(scene) {
                let angle = preferredPseudoAngle()
                DebugLog.shared.recordOrientation("pseudo", "matchDevice angle=\(Int(angle * 180 / .pi)) (cached err101)")
                PlayerOrientationState.shared.enterPseudoLandscape(radians: angle)
                return
            }
            apply(preferredLandscapeMask(), force: true)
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
        // 新请求作废之前挂起的重试与核对（例如退出播放页强转竖屏后，旧的横屏重试不能再把页面转回去）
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

    /// 发起第 `attempt` 次方向请求；非 101 失败或 0.5 秒后方向仍不符就延迟 0.25 秒重试，最多 2 次
    private static func requestOrientation(_ mask: UIInterfaceOrientationMask,
                                           token: Int,
                                           attempt: Int) {
        guard let scene = currentScene() else {
            DebugLog.shared.recordOrientation("request", "target=\(maskName(mask)) attempt=\(attempt) no scene → skipped")
            return
        }
        // 第 2 次尝试（attempt == 1）若请求单向横屏失败，放宽为 .landscape 增加原生/经典单开成功率
        let reqMask: UIInterfaceOrientationMask = (attempt == 1 && !mask.contains(.portrait)) ? .landscape : mask
        DebugLog.shared.recordOrientation("request", "target=\(maskName(reqMask)) attempt=\(attempt) token=\(token)")

        scene.requestGeometryUpdate(.iOS(interfaceOrientations: reqMask)) { error in
            let nsError = error as NSError
            let domain = nsError.domain
            let code = nsError.code
            let desc = nsError.localizedDescription
            // 回调可能不在主线程，回到主线程再判断（仅传递 Sendable 基础值）
            Task { @MainActor in
                handleGeometryError(domain: domain, code: code, description: desc,
                                    mask: mask, token: token, attempt: attempt)
            }
        }
        // 回调不一定触发（方向变更被系统吞掉时），0.5 秒后按实际方向核对一次
        checkTask?.cancel()
        checkTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, token == generation else { return }
            if isSatisfied(mask) {
                DebugLog.shared.recordOrientation("check", "target=\(maskName(mask)) attempt=\(attempt) satisfied")
                return
            }
            DebugLog.shared.recordOrientation("check", "target=\(maskName(mask)) attempt=\(attempt) not satisfied → retry")
            retryOrientation(mask, token: token, attempt: attempt)
        }
    }

    private static func handleGeometryError(domain: String,
                                            code: Int,
                                            description: String,
                                            mask: UIInterfaceOrientationMask,
                                            token: Int,
                                            attempt: Int) {
        // 严格使用字符串字面量匹配，杜绝引入非弱外部符号 _UISceneErrorDomain
        let isWindowingDenied = (domain == "UISceneErrorDomain") && (code == 101 || code == 100)
        DebugLog.shared.recordOrientation(
            "error",
            "target=\(maskName(mask)) attempt=\(attempt) domain=\(domain) code=\(code) \(description.prefix(80))"
        )
        guard token == generation else { return }
        guard isWindowingDenied else {
            retryOrientation(mask, token: token, attempt: attempt)
            return
        }
        // 立即短路 500ms 核对与无效重试
        retriedAttempt = attempt
        checkTask?.cancel()
        checkTask = nil
        retryTask?.cancel()
        retryTask = nil

        let wantLandscape = !mask.contains(.portrait)
        guard wantLandscape else {
            AppDelegate.orientationLock = .portrait
            return
        }
        guard let scene = currentScene() else {
            AppDelegate.orientationLock = .allButUpsideDown
            return
        }
        logSceneDiagnostics(scene)
        guard !isSatisfied(mask) else { return }
        attemptKVCFallbackThenPseudo(mask: mask, scene: scene, token: token)
    }

    /// Tier 2 → Tier 3：单次 KVC 探测（280ms），失败后恢复 orientationLock=.allButUpsideDown 并切入 UIKit 旋转全屏
    private static func attemptKVCFallbackThenPseudo(mask: UIInterfaceOrientationMask,
                                                     scene: UIWindowScene,
                                                     token: Int) {
        let rawTarget: Int = (mask == .landscapeLeft)
            ? UIInterfaceOrientation.landscapeLeft.rawValue
            : UIInterfaceOrientation.landscapeRight.rawValue
        AppDelegate.orientationLock = mask
        refreshControllers(in: scene)

        usedKVCInSession = true
        UIDevice.current.setValue(UIDeviceOrientation.unknown.rawValue, forKey: "orientation")
        UIDevice.current.setValue(rawTarget, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
        DebugLog.shared.recordOrientation("kvc", "sent raw=\(rawTarget) target=\(maskName(mask))")

        retryTask = Task { @MainActor [weak scene] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled, token == generation else { return }
            if isSatisfied(mask) {
                DebugLog.shared.recordOrientation("kvc", "satisfied → real landscape")
                return
            }
            // KVC 无效：缓存当前 scene、复位 KVC、恢复 .allButUpsideDown（不锁死物理旋转），切入 UIKit 容器旋转
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
            usedKVCInSession = false
            AppDelegate.orientationLock = .allButUpsideDown
            if let active = scene ?? currentScene() {
                deniedSceneID = ObjectIdentifier(active)
                refreshControllers(in: active)
            }

            let angle = preferredPseudoAngle()
            DebugLog.shared.recordOrientation("pseudo", "enter angle=\(Int(angle * 180 / .pi)) (err101+kvc_failed)")
            PlayerOrientationState.shared.enterPseudoLandscape(radians: angle)
        }
    }

    private static func logSceneDiagnostics(_ scene: UIWindowScene) {
        let iface = scene.effectiveGeometry.interfaceOrientation.rawValue
        let device = UIDevice.current.orientation.rawValue
        let boundsDesc = scene.windows.first { !$0.isHidden }.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" } ?? "n/a"
        DebugLog.shared.recordOrientation(
            "scene",
            "iface=\(iface) device=\(device) state=\(scene.activationState.rawValue) windows=\(scene.windows.count) bounds=\(boundsDesc) lock=\(maskName(AppDelegate.orientationLock))"
        )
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

    /// 递归刷新整条 VC 链（包含 presentedViewController 与 children），确保 fullScreenCover + 嵌入容器全员重查方向
    private static func refreshControllers(in scene: UIWindowScene) {
        var visited = Set<ObjectIdentifier>()
        func refreshTree(_ vc: UIViewController) {
            guard visited.insert(ObjectIdentifier(vc)).inserted else { return }
            vc.setNeedsUpdateOfSupportedInterfaceOrientations()
            for child in vc.children { refreshTree(child) }
            if let presented = vc.presentedViewController { refreshTree(presented) }
        }
        for window in scene.windows {
            if let root = window.rootViewController { refreshTree(root) }
        }
    }

    private static func currentScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }
}
