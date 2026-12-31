import Combine
import MediaPlayer
import SwiftUI
import UIKit

// MARK: - 独立播放器窗口

/// 播放器专用窗口。`allowedOrientations` 决定它能不能横屏：
/// 横屏播放时是 `.landscape`，切回竖屏小窗时是 `.portrait`。
final class PlayerWindow: UIWindow {
    var allowedOrientations: UIInterfaceOrientationMask = .landscape

    private var volumeHUDGuard: MPVolumeView?
    /// 调音量（滑动手势、音量键）时，系统只有在 App 里有一个「看得见」的 MPVolumeView 才不弹自带的音量条。
    /// 播放器窗口刚创建时 alpha 是 0（要等转好屏才淡入），那时登记的音量控件会被系统当成不可见，
    /// 结果音量条照样弹出来、盖在播放页自己的音量提示上面。
    /// 所以窗口真正可见之后（以及 App 回到前台后）再放一个新的；它几乎透明、不接收触摸，只是让系统知道「播放页自己管音量」。
    func installVolumeHUDGuard() {
        volumeHUDGuard?.removeFromSuperview()
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 100, height: 30))
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        addSubview(view)
        volumeHUDGuard = view
    }
}

final class PlayerHostingController: UIHostingController<AnyView> {
    /// 方向变化结束（含动画）后回调，用来在转好之后再淡入
    var onRotated: (() -> Void)?

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        (view.window as? PlayerWindow)?.allowedOrientations ?? .landscape
    }
    override var shouldAutorotate: Bool { true }

    /// 看视频时底部的横条（回桌面指示条）自动隐藏
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    /// 横屏时底边先交给播放器：贴着底边起手的横滑能直接快进快退，不会被「上滑回桌面」的系统手势先截走、
    /// 拖了没反应；要回桌面就在底边连续上滑两次（和系统视频播放器一样）。顶边不推迟，下拉控制中心照常。
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        view.bounds.width > view.bounds.height ? [.bottom] : []
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            self?.setNeedsUpdateOfHomeIndicatorAutoHidden()
            self?.onRotated?()
        }
    }
}

/// 横屏关闭时接手播放器窗口的全黑控制器。
/// 换上时仍按横屏（窗口不会被立刻改成竖屏），之后再改成只支持竖屏，让场景走正常的转屏流程——这样能拿到
/// 「转屏结束」的回调。改竖屏之前全局关掉了 UIView 动画，系统这次转屏的时长是 0，一下子就转完；
/// 页面照样要等这个回调才露出来（万一系统还是转了动画，也不会在转的时候露出来）。
/// 转屏时画面全黑、状态栏和底部横条都藏着，看不到任何东西在转；转好后和参考 App 一样，
/// 白字状态栏先在黑屏上淡出来，页面再在它下面从黑里淡出来，最后状态栏换成页面自己的样式。
final class PlayerExitController: UIViewController {
    /// 系统开始转屏，带上这次转屏的时长（关了动画时应该是 0），只用来记诊断
    var onWillRotate: ((TimeInterval) -> Void)?
    var onRotated: (() -> Void)?
    var orientations: UIInterfaceOrientationMask = .landscape
    /// 黑屏上是白字；页面淡完以后换成 `pageStatusBarStyle`
    var statusBarStyle: UIStatusBarStyle = .lightContent
    /// 页面自己的状态栏样式（跟随 App 外观：浅色是黑字、深色是白字）
    var pageStatusBarStyle: UIStatusBarStyle = .lightContent
    /// 转好竖屏后才设为 true：状态栏先在黑屏上淡出来
    var statusBarVisible = false
    /// 页面开始淡出来时才设为 true：底部横条和页面一起出现
    var homeIndicatorVisible = false

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { orientations }
    override var shouldAutorotate: Bool { true }
    override var preferredStatusBarStyle: UIStatusBarStyle { statusBarStyle }
    override var prefersStatusBarHidden: Bool { !statusBarVisible }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
    /// 黑屏时和横屏播放一样让底部横条自动隐藏，不会看到它从横屏的底边跳到竖屏的底边
    override var prefersHomeIndicatorAutoHidden: Bool { !homeIndicatorVisible }

    override func loadView() {
        let view = UIView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        self.view = view
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        onWillRotate?(coordinator.transitionDuration)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.onRotated?()
        }
    }
}

/// 打开 / 关闭播放器窗口。同一时间只有一个播放器。
@MainActor
final class PlayerWindowController {
    static let shared = PlayerWindowController()

    private init() {
        // 从后台回来后系统会重新判断哪些音量控件在屏幕上，窗口已经可见时重新放一个
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let window = self?.window, window.alpha > 0.5, !window.isHidden else { return }
                window.installVolumeHUDGuard()
            }
        }
        // 兜底：若横屏关闭期间切入后台，确保全局 UIView 动画不会被永久留在关闭态
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.animationsPausedForExit else { return }
                self.resumeAnimationsAfterExit()
            }
        }
    }

    private(set) var window: PlayerWindow?
    private var host: PlayerHostingController?
    private var onDismissed: (() -> Void)?
    private var revealed = false
    /// 打开时要不要横屏：要横屏的话，窗口真的转成横屏以后才淡入，避免先露出竖屏那一帧
    private var wantsLandscape = false
    private var revealTask: Task<Void, Never>?
    private var revealWaiters: [CheckedContinuation<Void, Never>] = []
    /// 播放期间暂时隐藏的主窗口：系统校验「支持的方向」时会把它也算进去，它只支持竖屏，横屏请求就被拒绝
    private var hiddenMain: UIWindow?
    /// 播放页已经开始关闭淡出：晚到的转屏重试、淡入都不再执行
    private var closing = false
    /// 横屏关闭的收尾：播放器窗口已经切成全黑，等场景在黑屏里转回竖屏，再放回主窗口、让黑屏淡掉
    private(set) var exitingWindow: PlayerWindow?
    /// 兜底：没等到转屏结束的回调时，场景报竖屏后再等一整段转屏时长（0.5 秒）才收尾，最多等 1.1 秒
    private var exitWatch: Task<Void, Never>?
    /// 点关闭、画面切黑的那一刻；黑屏多久从这里算
    private var blackCutAt: Date?
    private var exitStartedAt = Date()
    /// 为了让系统瞬间转完屏，横屏关闭收尾期间全局关掉了 UIView 动画；淡出前（或被新的播放打断时）一定要恢复
    private var animationsPausedForExit = false
    /// 每次横屏关闭收尾加一：上一次收尾晚到的「恢复动画」不会把新一次收尾关掉的动画提前打开
    private var exitGeneration = 0
    /// 最近一次横屏关闭的时间线（从切黑算起），附在「复制播放诊断信息」里；下次打开播放器也保留，方便真机核对节奏
    private var closeLog: [String] = []
    /// 按参考 App 录屏逐帧量出来的节奏：切黑后约 0.06 秒白字状态栏用约 0.12 秒在黑屏上淡出来；
    /// 切黑后 0.17 秒页面开始淡出来，先慢后快再慢（ease-in-out）0.25 秒淡完，大约 0.42 秒整个关完
    static let exitBlackHold: TimeInterval = 0.17
    static let exitFadeDuration: TimeInterval = 0.25
    static let exitStatusBarFade: TimeInterval = 0.12
    /// 这一次弹出的标记。关闭只认自己弹出的那个窗口：别的播放入口复位状态时，不会把正在播的窗口误关掉。
    private var token: UUID?
    /// 每发起一轮转屏请求加一：旧一轮的重试看到编号变了就停下，不和新一轮（比如点了横竖屏按钮）打架。
    private var orientationRound = 0
    /// 连点防抖：旋转动画期间 0.35s 内重复点横竖屏按钮只认第一次，防止来回错乱
    private var lastManualToggleAt = Date.distantPast
    /// 最近一次写入 DebugLog 的方向查询摘要，避免重复刷屏
    private var lastLoggedQuery = ""
    /// 容器降级模式（fullScreenCover）是否正在播放中
    private var inWindowSessionActive = false
    /// 每次进入或退出 fullScreenCover 会话加一：取消尚未执行的延迟转屏或退场兜底任务
    private var inWindowSessionID = 0
    /// 挂起的进场自动横屏任务，便于用户手动点击或退出时立即取消
    private var inWindowAutoLandscapeTask: Task<Void, Never>?
    /// 标记 fullScreenCover 会话是否调用了 beginGeneratingDeviceOrientationNotifications，确保成对释放
    private var inWindowGeneratingOrientation = false
    /// 最近一次打开播放器的转屏过程和主线程卡顿，附在「复制播放诊断信息」里，真机排查不用开调试文字。
    private var log: [String] = []
    private var presentedAt = Date()
    private var watchdog: Task<Void, Never>?

    var isPresented: Bool { window != nil }
    /// 播放器窗口还在转屏、尚未显示：可先在后台预热并暂停在首帧，等窗口淡入那一刻立刻起播
    var needsRevealHold: Bool { window != nil && !revealed && !closing }

    /// 播放器窗口本身固定深色（这样状态栏文字是白的、系统控件也是深色），
    /// 竖屏页面的信息区和面板要跟随的是 App 当前的外观，读主窗口实际生效的模式。
    var appColorScheme: ColorScheme {
        let scene = window?.windowScene ?? activeScene()
        let main = hiddenMain ?? mainWindow(in: scene)
        // 根控制器的外观比窗口更准：SwiftUI 的 preferredColorScheme 设在根控制器上
        let traits = main?.rootViewController?.traitCollection ?? main?.traitCollection
        return traits?.userInterfaceStyle == .light ? .light : .dark
    }

    /// 这个标记对应的窗口是不是还开着
    func isShowing(_ token: UUID) -> Bool { window != nil && self.token == token }

    /// 默认直接横屏播放；界面预览里只有「横屏」设计稿是横屏
    nonisolated static var startsInLandscape: Bool {
        !(InterfacePreview.active && InterfacePreview.screen != "landscape")
    }

    /// 统一采用 v1.10.9 验证通过的 fullScreenCover + PlayerOrientation 动态方向锁，
    /// 不依赖 RuntimeEnvironment 环境变量猜测（仅保留隐藏 opt-in 键供排查对照）。
    nonisolated static var usesFullScreenCover: Bool {
        !UserDefaults.standard.bool(forKey: "player.useSeparateWindow")
    }

    private func activeScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    }

    private func mainWindow(in scene: UIWindowScene?) -> UIWindow? {
        let candidates = scene?.windows.filter { !($0 is PlayerWindow) && $0.windowLevel == .normal } ?? []
        // 优先选当前 keyWindow 或 SwiftUI 宿主窗口，避免误选 Gnoix 容器的辅助/浮层窗口
        return candidates.first { !$0.isHidden && $0.isKeyWindow }
            ?? candidates.first {
                !$0.isHidden && $0.rootViewController.map { String(describing: type(of: $0)).contains("UIHostingController") } == true
            }
            ?? candidates.first { !$0.isHidden }
            ?? candidates.first
    }

    /// 弹出播放器窗口，返回这次弹出的标记（关闭时要带上）。
    /// `onDismissed` 在窗口被调用方以外的原因关掉时调用（被新的播放顶替、没有可用的场景），让调用方把自己的状态复位。
    @discardableResult
    func present(_ root: AnyView, token requestedToken: UUID = UUID(), landscape: Bool,
                 onDismissed: @escaping () -> Void) -> UUID? {
        if window != nil {
            // 另一个入口要播放时，正在播的窗口让位：先关掉它、通知它的入口复位，再弹出新的。
            // 例如磁力页从 BT 播放改用 115 播放：关旧窗口和开新窗口发生在同一次刷新里，两边的回调谁先谁后不固定，
            // 以前新窗口先到时会被直接忽略，115 播放就再也打不开。
            let previous = self.onDismissed
            dismiss(replacing: true)
            previous?()
        }
        // 上一次横屏关闭还在收尾（黑屏里转竖屏中）：直接撤掉它，还藏着的主窗口交给这一次
        abandonExit()
        if inWindowSessionActive {
            inWindowAutoLandscapeTask?.cancel()
            inWindowAutoLandscapeTask = nil
            inWindowSessionActive = false
            inWindowSessionID += 1
            endInWindowDeviceOrientation()
        }
        blackCutAt = nil
        pendingDebug = []
        log = []
        lastLoggedQuery = ""
        presentedAt = Date()
        guard let scene = activeScene() else {
            AppDelegate.orientationLock = .portrait
            restoreMain()
            onDismissed()
            return nil
        }
        self.onDismissed = onDismissed
        revealed = false
        closing = false
        wantsLandscape = landscape
        debug("打开 横屏=\(landscape) 设备方向=\(UIDevice.current.orientation.rawValue) 场景方向=\(scene.effectiveGeometry.interfaceOrientation.rawValue)")
        if landscape {
            // 主窗口只支持竖屏，它可见时系统会拒绝横屏请求：在播放器窗口出来之前就先藏好，
            // 不再等 80 毫秒以后才藏（那时第一次转屏请求很可能已经按「主窗口可见」被拒绝了）。
            hideMain(in: scene)
        } else {
            // 竖屏打开时主窗口要在下面露着
            restoreMain()
        }

        let player = PlayerWindow(windowScene: scene)
        player.allowedOrientations = landscape ? .landscape : .portrait
        AppDelegate.orientationLock = player.allowedOrientations
        refreshAllControllers(in: scene)
        player.overrideUserInterfaceStyle = .dark
        player.backgroundColor = .clear
        // 窗口层级必须比主窗口高，同时保持透明：竖屏关闭时淡出会露出下面的页面
        player.windowLevel = UIWindow.Level.normal + 1
        player.isOpaque = false

        let host = PlayerHostingController(rootView: root)
        host.view.backgroundColor = .clear
        host.onRotated = { [weak self] in self?.revealWhenReady() }
        player.rootViewController = host
        player.alpha = 0
        player.makeKeyAndVisible()

        self.window = player
        self.host = host
        self.token = requestedToken
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()

        if landscape {
            // 等窗口成为 key window、系统登记完它的支持方向，再请求转屏
            Task { @MainActor [weak self, weak player] in
                try? await Task.sleep(nanoseconds: 80_000_000)
                // 只对这一次弹出的窗口生效：期间关掉又打开了新的，就不再动它
                guard let self, let player, self.window === player, !self.closing else { return }
                self.requestOrientation(Self.preferredLandscape(), in: scene)
            }
        } else {
            reveal()
        }
        // 兜底：方向没变化（已经是横屏、模拟器不转、系统拒绝）时也要显示出来
        revealTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self?.reveal()   // 兜底：转屏一直没成功（被系统拒绝、主线程被占住）时，也不能一直黑着
        }
        startWatchdog()
        return requestedToken
    }

    /// 播放页里的「横屏 / 竖屏」按钮
    func setLandscape(_ landscape: Bool) {
        if window == nil {
            inWindowAutoLandscapeTask?.cancel()
            inWindowAutoLandscapeTask = nil
            PlayerOrientation.setLandscape(landscape)
            return
        }
        guard let window, !closing, let scene = window.windowScene else { return }
        let now = Date()
        guard now.timeIntervalSince(lastManualToggleAt) > 0.35 else { return }
        lastManualToggleAt = now

        // 竖屏打开的播放器要转横屏时，主窗口还可见；它只支持竖屏，会让系统拒绝横屏请求。
        if landscape { hideMain(in: scene) }
        let allowed: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        syncOrientationLock(allowed, in: scene)
        requestOrientation(landscape ? Self.preferredLandscape() : .portrait, in: scene)
    }

    // MARK: 默认路径：fullScreenCover + PlayerOrientation（复用 v1.10.9）

    /// 进入 `fullScreenCover` 播放会话：保留全部 HPlayer 播放内核与 UI，
    /// 方向控制委托给 `PlayerOrientation`（真实横屏优先 + KVC 探测 + UIKit 容器旋转兜底）。
    func enterInWindowPlayback(landscape: Bool) {
        abandonExit()
        inWindowAutoLandscapeTask?.cancel()
        inWindowAutoLandscapeTask = nil
        PlayerOrientationState.shared.exitPseudoLandscape()
        inWindowSessionActive = true
        inWindowSessionID += 1
        let session = inWindowSessionID
        blackCutAt = nil
        pendingDebug = []
        log = []
        lastLoggedQuery = ""
        presentedAt = Date()
        beginInWindowDeviceOrientation()
        startWatchdog()

        let sceneOri = activeScene()?.effectiveGeometry.interfaceOrientation.rawValue ?? -1
        DebugLog.shared.recordOrientation(
            "enter",
            "mode=fullScreenCover isContainer=\(RuntimeEnvironment.isContainer) wantLandscape=\(landscape) scene=\(sceneOri)"
        )
        debug("打开(cover) isContainer=\(RuntimeEnvironment.isContainer) wantLandscape=\(landscape) scene=\(sceneOri)")
        // t=0ms：先解锁全方向并匹配当前物理握持方向，不与 fullScreenCover 350ms 模态转场争抢
        PlayerOrientation.allowAll()
        PlayerOrientation.matchDevice()

        // 若调用方要求横屏起播（startsInLandscape == true），等模态转场完全落定（420ms）后主动请求横屏全屏；
        // 原生 iOS / Gnoix 经典单开 → 真横屏；Gnoix 多任务 Code=101 → KVC 探测后自动切入 UIKit 容器旋转全屏。
        if landscape {
            inWindowAutoLandscapeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 420_000_000)
                guard !Task.isCancelled, let self,
                      self.inWindowSessionActive,
                      self.inWindowSessionID == session,
                      self.window == nil else { return }
                PlayerOrientation.enterInitialLandscapeIfNeeded()
            }
        }
    }

    /// 退出 `fullScreenCover` 播放会话（幂等）：
    /// 可在 `willClose()` 与 `onDisappear`（兜底清理）中重复调用。
    func exitInWindowPlayback() {
        inWindowAutoLandscapeTask?.cancel()
        inWindowAutoLandscapeTask = nil
        let wasActive = inWindowSessionActive
        inWindowSessionActive = false
        inWindowSessionID += 1
        if wasActive {
            watchdog?.cancel()
            watchdog = nil
            endInWindowDeviceOrientation()
        }
        // 仍有独立 PlayerWindow（或退场黑屏窗口）接管方向时，不越权改动全局锁
        guard window == nil, exitingWindow == nil else { return }
        let needForce = PlayerOrientation.isLandscape
        let wasPseudo = PlayerOrientationState.shared.isPseudoLandscape
        guard wasActive || needForce || wasPseudo || AppDelegate.orientationLock != .portrait else { return }
        DebugLog.shared.recordOrientation("exit", "forcePortrait=\(needForce) wasPseudo=\(wasPseudo)")
        PlayerOrientation.resetOnExit(forcePortrait: needForce)
    }

    private func beginInWindowDeviceOrientation() {
        guard !inWindowGeneratingOrientation else { return }
        inWindowGeneratingOrientation = true
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    }

    private func endInWindowDeviceOrientation() {
        guard inWindowGeneratingOrientation else { return }
        inWindowGeneratingOrientation = false
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private func hideMain(in scene: UIWindowScene) {
        guard hiddenMain == nil, let main = mainWindow(in: scene) else { return }
        main.isHidden = true
        hiddenMain = main
        let presented = main.rootViewController?.presentedViewController
        debug("隐藏主窗 presented=\(presented.map { String(describing: type(of: $0)) } ?? "无") state=\(scene.activationState.rawValue)")
    }

    /// 把藏起来的主窗口放回来（只在场景是竖屏、或主窗口本来就该露着的时候调用）
    private func restoreMain() {
        guard let main = hiddenMain else { return }
        hiddenMain = nil
        main.isHidden = false
    }

    private static func isLandscape(_ window: UIWindow) -> Bool {
        (window.windowScene?.effectiveGeometry.interfaceOrientation.isLandscape ?? false) || window.bounds.width > window.bounds.height
    }

    /// 播放页开始关闭时调用，返回 true 表示走了横屏的「切黑」关法（播放页不用再做淡出，直接关）：
    /// - 横屏：不能现在放回只支持竖屏的主窗口——它一可见，系统会先把整个首页按横屏重排一遍，再把场景强行转回竖屏，
    ///   主线程卡上一两秒，横屏画面被留在竖屏的上半截。也不在画面可见时转屏（会看到页面转一圈、四角露黑边）。
    ///   和参考 App 一样：画面立刻切成全黑，黑屏里瞬间转回竖屏，白字状态栏先在黑屏上淡出来，
    ///   切黑约 0.17 秒后页面用 0.25 秒从黑里淡出来（见 `dismiss`、`finishExit`）；
    /// - 竖屏：先把主窗口放回来，播放页整页淡出时露出的就是它。
    @discardableResult
    func willClose() -> Bool {
        if window == nil {
            inWindowAutoLandscapeTask?.cancel()
            inWindowAutoLandscapeTask = nil
            if PlayerOrientationState.shared.isPseudoLandscape && !PlayerOrientation.isLandscape {
                // 保持 UIKit 旋转态完成 300ms closeFade，真正复位留到 onDisappear -> exitInWindowPlayback()
                AppDelegate.orientationLock = .portrait
                return false
            }
            // fullScreenCover 模式：委托 PlayerOrientation 切回竖屏；
            // 返回 false 让播放页走 310ms 淡出遮挡转竖屏后再 dismiss()，与 v1.10.9 时序一致。
            exitInWindowPlayback()
            return false
        }
        guard let window, !closing else { return false }
        closing = true
        revealTask?.cancel()
        revealTask = nil
        orientationRound += 1
        resumeRevealWaiters()
        if hiddenMain != nil, Self.isLandscape(window) {
            window.backgroundColor = .black
            window.alpha = 1
            host?.view.isHidden = true
            blackCutAt = Date()
            startCloseLog("切黑")
            debug("关闭：横屏，切黑")
            return true
        }
        restoreMain()
        return false
    }

    /// 关闭这次弹出的窗口；标记对不上（窗口已经被新的播放顶替）就什么都不做。
    func dismiss(token: UUID) {
        guard self.token == token else { return }
        dismiss(replacing: false)
    }

    /// 关闭：卸下播放器窗口，放回主窗口，场景回到竖屏。
    /// 横屏、主窗口还藏着时不能直接放回（会和横屏场景冲突，见 `willClose`）：播放器窗口换成全黑的竖屏控制器，
    /// 黑屏里转回竖屏，转好以后放回主窗口，再让黑屏淡掉。
    /// `replacing`：被新的播放顶替，主窗口先不放回，交给新的那次弹出处理。
    private func dismiss(replacing: Bool = false) {
        guard let player = window else { return }
        let scene = player.windowScene
        let cutAt = blackCutAt
        blackCutAt = nil
        revealTask?.cancel()
        revealTask = nil
        resumeRevealWaiters()
        window = nil
        host = nil
        token = nil
        closing = false
        orientationRound += 1
        watchdog?.cancel()
        watchdog = nil
        onDismissed = nil
        debugLabel = nil
        debugLines = []
        pendingDebug = []
        UIDevice.current.endGeneratingDeviceOrientationNotifications()

        if replacing {
            removeWindow(player)
            return
        }
        if hiddenMain != nil, let scene, Self.isLandscape(player) {
            // 不是从播放页的关闭按钮来的（没走 willClose）：这一刻才切黑
            if cutAt == nil { startCloseLog("切黑（直接关闭）") }
            beginExit(player, in: scene, cutAt: cutAt ?? Date())
            return
        }
        removeWindow(player)
        restoreMain()
        let main = mainWindow(in: scene)
        AppDelegate.orientationLock = .portrait
        if let scene { refreshAllControllers(in: scene) }
        main?.makeKey()
        scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
    }

    private func removeWindow(_ player: PlayerWindow) {
        player.isHidden = true
        player.rootViewController = nil
    }

    /// 横屏关闭的收尾（主窗口还藏着）：窗口换成全黑的控制器，关掉动画后在黑屏里瞬间转回竖屏；
    /// 转屏回调来了才收尾（见 `finishExit`）。
    private func beginExit(_ player: PlayerWindow, in scene: UIWindowScene, cutAt: Date) {
        exitingWindow = player
        exitStartedAt = cutAt
        exitGeneration += 1
        player.isUserInteractionEnabled = false
        player.backgroundColor = .black
        player.alpha = 1
        let exit = PlayerExitController()
        exit.pageStatusBarStyle = appColorScheme == .light ? .darkContent : .lightContent
        exit.onWillRotate = { [weak self] duration in
            self?.closeNote(String(format: "系统开始转屏，时长 %.2f 秒", duration))
        }
        // 回调是在系统转屏的流程里调的：放到下一轮再收尾，不在系统转屏的中途放回主窗口
        exit.onRotated = { [weak self] in
            Task { @MainActor in self?.finishExit(by: "转屏回调") }
        }
        // 换上时仍按场景当前的方向（一般是横屏），窗口保持原样
        exit.orientations = scene.effectiveGeometry.interfaceOrientation.isLandscape ? .landscape : .portrait
        UIView.performWithoutAnimation {
            player.rootViewController = exit
            player.layoutIfNeeded()
        }
        // 先关掉 UIView 动画，再改成只支持竖屏：系统这次转屏的时长变成 0，在全黑里一下子转完，
        // 不用再干等 0.3～0.4 秒的转屏动画，黑屏就能和参考 App 一样短。
        // 动画一直关到转屏回调来了、主窗口在黑屏下面放回来以后才恢复（a497e64 场景一报竖屏就恢复，系统还没真正转屏，页面跟着转了进来）。
        pauseAnimationsForExit()
        player.allowedOrientations = .portrait
        exit.orientations = .portrait
        AppDelegate.orientationLock = .portrait
        refreshAllControllers(in: scene)
        closeNote("关动画，请求竖屏")
        debug("关闭：黑屏里转回竖屏")
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { [weak self] error in
            // 只记一笔：转没转过去由转屏回调和下面的兜底决定
            Task { @MainActor in self?.closeNote("竖屏请求被拒绝 \(error.localizedDescription)") }
        }
        exitWatch = Task { @MainActor [weak self, weak player, weak scene] in
            var portraitSince: Date?
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard !Task.isCancelled, let self, let player, self.exitingWindow === player else { return }
                let now = Date()
                if portraitSince == nil, let scene, !scene.effectiveGeometry.interfaceOrientation.isLandscape {
                    portraitSince = now
                    self.closeNote("场景报竖屏")
                }
                // 正常都会等到转屏回调；万一没有：场景报竖屏后再等一整段转屏时长（0.5 秒），总共最多等 1.1 秒
                let rotated = portraitSince.map { now.timeIntervalSince($0) >= 0.5 } ?? false
                if rotated || now.timeIntervalSince(self.exitStartedAt) >= 1.1 {
                    self.debug("关闭：没等到转屏回调，兜底收尾")
                    self.finishExit(by: "兜底")
                    return
                }
            }
        }
    }

    /// 转屏已经结束：趁动画还关着、在黑屏下面放回主窗口（它藏着的时候一直是竖屏，不用重排，也不会转）。
    /// 之后照参考 App 的节奏（见 `exitBlackHold`）：
    /// 1. 恢复动画，白字状态栏在黑屏上淡出来；
    /// 2. 从切黑算 0.17 秒（回调来得晚也至少等放回页面后 0.05 秒，让页面先画好），页面和底部横条在状态栏下面
    ///    先慢后快再慢地用 0.25 秒从黑里淡出来；
    /// 3. 淡完后状态栏换成页面自己的样式（浅色外观白字换黑字，交叉淡入），再撤掉黑窗口。
    private func finishExit(by reason: String) {
        guard let player = exitingWindow else { return }
        exitingWindow = nil
        exitWatch?.cancel()
        exitWatch = nil
        let scene = player.windowScene
        AppDelegate.orientationLock = .portrait
        UIView.performWithoutAnimation {
            restoreMain()
            let main = mainWindow(in: scene)
            main?.makeKey()
            if let scene { refreshAllControllers(in: scene) }
            main?.layoutIfNeeded()
        }
        if let scene, scene.effectiveGeometry.interfaceOrientation.isLandscape {
            // 系统没转过去（被拒绝）：补发一次竖屏请求，失败时执行一次守卫 KVC 兜底
            closeNote("场景仍是横屏，补发竖屏请求")
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { [weak self] error in
                let msg = error.localizedDescription
                Task { @MainActor in
                    guard let self, self.window == nil, self.exitingWindow == nil,
                          AppDelegate.orientationLock == .portrait else { return }
                    Self.attemptLegacyOrientationFallback(.portrait)
                    self.closeNote("补发竖屏失败，触发 KVC 兜底 \(msg)")
                }
            }
        }
        let exit = player.rootViewController as? PlayerExitController
        let fadeAt = max(Date().addingTimeInterval(0.05), exitStartedAt.addingTimeInterval(Self.exitBlackHold))
        let generation = exitGeneration
        closeNote(String(format: "转好（%@），放回页面", reason))
        Task { @MainActor [weak self] in
            // 再等一帧才恢复动画：放回主窗口这一轮的布局和系统转屏的收尾都在没有动画的状态下做完
            try? await Task.sleep(nanoseconds: 20_000_000)
            guard let self else { return }
            // 期间又开始了新的一次横屏关闭：动画由那一次负责恢复
            if self.exitGeneration == generation { self.resumeAnimationsAfterExit() }
            self.closeNote("状态栏出现")
            exit?.statusBarVisible = true
            UIView.animate(withDuration: Self.exitStatusBarFade) {
                exit?.setNeedsStatusBarAppearanceUpdate()
            }
            let wait = fadeAt.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            guard self.exitGeneration == generation else {
                self.removeWindow(player)
                return
            }
            self.closeNote("开始淡出")
            exit?.homeIndicatorVisible = true
            UIView.animate(withDuration: Self.exitFadeDuration, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                player.alpha = 0
                exit?.setNeedsUpdateOfHomeIndicatorAutoHidden()
            } completion: { _ in
                self.closeNote("淡完")
                // 深色外观页面本来就是白字状态栏，直接撤掉黑窗口
                guard let exit, exit.statusBarStyle != exit.pageStatusBarStyle else {
                    self.removeWindow(player)
                    return
                }
                exit.statusBarStyle = exit.pageStatusBarStyle
                UIView.animate(withDuration: 0.15) {
                    exit.setNeedsStatusBarAppearanceUpdate()
                } completion: { _ in
                    self.removeWindow(player)
                }
            }
        }
    }

    /// 新的播放要弹出时，上一次横屏关闭如果还在收尾，直接撤掉那个黑窗口；主窗口仍藏着，留给新的这次
    private func abandonExit() {
        // 关掉的动画先恢复：上一次收尾可能还在「转好了、等一帧再恢复动画」那一段
        resumeAnimationsAfterExit()
        guard let player = exitingWindow else { return }
        exitingWindow = nil
        exitWatch?.cancel()
        exitWatch = nil
        removeWindow(player)
    }

    private func pauseAnimationsForExit() {
        // 别处已经关着就不管：只恢复自己关掉的
        guard !animationsPausedForExit, UIView.areAnimationsEnabled else { return }
        UIView.setAnimationsEnabled(false)
        animationsPausedForExit = true
    }

    private func resumeAnimationsAfterExit() {
        guard animationsPausedForExit else { return }
        animationsPausedForExit = false
        UIView.setAnimationsEnabled(true)
    }

    private var closeLogStart = Date()

    private func startCloseLog(_ text: String) {
        closeLogStart = Date()
        closeLog = []
        closeNote(text)
    }

    private func closeNote(_ text: String) {
        closeLog.append(String(format: "%4.2fs ", Date().timeIntervalSince(closeLogStart)) + text)
        if closeLog.count > 20 { closeLog.removeFirst(closeLog.count - 20) }
    }

    // MARK: 内部

    /// 窗口已经是要的方向才显示；否则等转屏完成后再来
    private func revealWhenReady() {
        guard let window else { return }
        let isLandscape = window.bounds.width > window.bounds.height
        if !wantsLandscape || isLandscape { reveal() }
    }

    /// 播放页等转屏结束再开始加载视频：转屏期间主线程不被解码、建连接占住，转得更干净。
    /// 最多等到兜底时间；没有播放器窗口时立即返回。
    func waitUntilRevealed() async {
        guard window != nil, !revealed else { return }
        await withCheckedContinuation { revealWaiters.append($0) }
    }

    private func resumeRevealWaiters() {
        let waiters = revealWaiters
        revealWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func reveal() {
        guard !revealed, !closing, let window else { return }
        revealed = true
        revealTask?.cancel()
        resumeRevealWaiters()
        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut]) {
            window.alpha = 1
        } completion: { [weak window] _ in
            // 窗口淡入完成、真正可见以后再登记音量控件，系统才不会弹自带的音量条
            window?.installVolumeHUDGuard()
        }
    }

    /// 统一同步全局 orientationLock 与当前窗口允许方向，并刷新 scene 内所有窗口的 VC 方向缓存
    private func syncOrientationLock(_ mask: UIInterfaceOrientationMask, in scene: UIWindowScene?) {
        AppDelegate.orientationLock = mask
        if let window { window.allowedOrientations = mask }
        if let scene { refreshAllControllers(in: scene) }
    }

    private func refreshAllControllers(in scene: UIWindowScene) {
        for w in scene.windows {
            var controller = w.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                if let nav = current as? UINavigationController, let top = nav.topViewController {
                    top.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
                if let tab = current as? UITabBarController, let selected = tab.selectedViewController {
                    selected.setNeedsUpdateOfSupportedInterfaceOrientations()
                }
                controller = current.presentedViewController
            }
        }
    }

    /// 请求系统把界面转到指定方向，开始新的一轮（旧一轮的重试随之停下）。
    private func requestOrientation(_ mask: UIInterfaceOrientationMask, in scene: UIWindowScene) {
        orientationRound += 1
        attemptOrientation(mask, in: scene, round: orientationRound, attempt: 0)
    }

    /// 真机上刚打开的头一两秒，系统常常拒绝转屏，过一会儿再请求就能转过去（以前只试 3 次就放弃，
    /// 播放页停在竖屏，要手动点横屏按钮）。现在头 3 次没转成先按当前方向显示出来，
    /// 但不放弃：接着每 0.8 秒再请求一次，直到系统接受，最多大约 6 秒。
    private static let maxOrientationAttempts = 9

    private func attemptOrientation(_ mask: UIInterfaceOrientationMask, in scene: UIWindowScene, round: Int, attempt: Int) {
        let inWindow = (window == nil && inWindowSessionActive)
        let target = window
        guard round == orientationRound, (target != nil || inWindow) else { return }
        let wantLandscape = !mask.contains(.portrait)
        let allowed: UIInterfaceOrientationMask = wantLandscape ? .landscape : .portrait

        syncOrientationLock(allowed, in: scene)
        target?.makeKey()

        if attempt == 0 {
            let desc = scene.windows.map {
                "\(type(of: $0))\($0.isHidden ? "H" : "")\(Int($0.windowLevel.rawValue))\($0.isKeyWindow ? "K" : "")"
            }.joined(separator: ",")
            debug("windows=\(desc)")
            DebugLog.shared.recordOrientation("windows", desc)
        }

        // 第 0–1 次用精确侧向（.landscapeRight / .landscapeLeft / .portrait）；
        // 第 2 次起若仍未旋转，横屏改为宽掩码 .landscape 再试一次，规避部分环境对单向 mask 的限制
        let requestMask: UIInterfaceOrientationMask = (wantLandscape && attempt >= 2 && attempt % 2 == 0) ? .landscape : mask
        let winMaskText = target.map { Self.name($0.allowedOrientations) } ?? "cover"
        debug("请求\(Self.name(requestMask)) #\(attempt) lock=\(Self.name(AppDelegate.orientationLock)) 窗口=\(winMaskText)")
        DebugLog.shared.recordOrientation("request", "attempt=\(attempt) req=\(Self.name(requestMask)) lock=\(Self.name(AppDelegate.orientationLock)) mode=\(inWindow ? "cover" : "window")")

        scene.requestGeometryUpdate(.iOS(interfaceOrientations: requestMask)) { [weak self] error in
            let msg = error.localizedDescription
            Task { @MainActor in
                self?.debug("系统拒绝 #\(attempt)：\(msg)")
                DebugLog.shared.recordOrientation("error", "attempt=\(attempt) \(msg)")
            }
        }

        // 仅在首轮 requestGeometryUpdate 失败后（attempt == 1 或 3）尝试旧式 KVC 兜底：
        // 原生 iOS 16+ 上通常为无害 no-op，但在部分容器 hook / 兼容层可触发底层旋转链路。
        if attempt == 1 || attempt == 3 {
            Self.attemptLegacyOrientationFallback(mask)
            debug("触发 KVC 兜底 #\(attempt) -> \(Self.name(mask))")
            DebugLog.shared.recordOrientation("kvc", "attempt=\(attempt) target=\(Self.name(mask))")
        }

        let delay: UInt64 = attempt < 2 ? 450_000_000 : 800_000_000
        Task { @MainActor [weak self, weak target, weak scene] in
            try? await Task.sleep(nanoseconds: delay)
            // 期间窗口被关掉、换成了新的，或者又发起了新的一轮，就不再管这一轮
            guard let self, let scene, round == self.orientationRound else { return }
            if inWindow {
                guard self.window == nil, self.inWindowSessionActive else { return }
            } else {
                guard let target, self.window === target else { return }
            }
            let sceneLandscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
            let refWindow = target ?? self.mainWindow(in: scene)
            let boundsLandscape = refWindow.map { $0.bounds.width > $0.bounds.height } ?? sceneLandscape
            let boundsText = refWindow.map { "\(Int($0.bounds.width))×\(Int($0.bounds.height))" } ?? "n/a"
            let logBounds = refWindow.map { "\(Int($0.bounds.width))x\(Int($0.bounds.height))" } ?? "n/a"
            self.debug("结果 #\(attempt) scene=\(scene.effectiveGeometry.interfaceOrientation.rawValue) 窗口=\(boundsText)")
            DebugLog.shared.recordOrientation("check", "attempt=\(attempt) scene=\(scene.effectiveGeometry.interfaceOrientation.rawValue) bounds=\(logBounds)")

            // 只有场景方向与窗口 bounds 均匹配目标方向时才算完成并结束重试
            let satisfied = wantLandscape ? (sceneLandscape && boundsLandscape) : (!sceneLandscape && !boundsLandscape)
            if satisfied {
                if !inWindow { self.revealWhenReady() }
                return
            }
            if !inWindow, attempt == 2 {
                // 先按当前方向显示，不让用户一直对着黑屏；后面转过去时画面会跟着转
                self.debug("头 3 次没转成，先显示，继续重试")
                self.reveal()
            }
            if attempt + 1 < Self.maxOrientationAttempts {
                self.attemptOrientation(mask, in: scene, round: round, attempt: attempt + 1)
            } else {
                self.debug("转屏失败，保持当前方向")
                if !inWindow { self.reveal() }
            }
        }
    }

    /// 守卫式 KVC 兜底：
    /// Apple 定义中 UIInterfaceOrientation.landscapeRight.rawValue(3) == UIDeviceOrientation.landscapeLeft.rawValue(3)，
    /// UIInterfaceOrientation.landscapeLeft.rawValue(4) == UIDeviceOrientation.landscapeRight.rawValue(4)，
    /// 直接传入对应 UIInterfaceOrientation.rawValue 即可让界面对齐目标方向。
    private static func attemptLegacyOrientationFallback(_ mask: UIInterfaceOrientationMask) {
        let target: UIInterfaceOrientation
        if mask.contains(.portrait) {
            target = .portrait
        } else if mask == .landscapeLeft {
            target = .landscapeLeft
        } else {
            target = .landscapeRight
        }
        UIDevice.current.setValue(target.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
    }

    private static func name(_ mask: UIInterfaceOrientationMask) -> String {
        switch mask {
        case .portrait: return "竖"
        case .landscape: return "横"
        case .landscapeLeft: return "横L"
        case .landscapeRight: return "横R"
        default: return "?\(mask.rawValue)"
        }
    }

    // MARK: 原型调试信息（验证通过后删掉）

    /// 验证通过，不再在播放页上显示调试文字；排查问题时改成 true
    private static let showsDebugLabel = false
    private var debugLabel: UILabel?
    private var debugLines: [String] = []
    private var pendingDebug: [String] = []

    /// 系统问「这个窗口支持哪些方向」时也记一笔（AppDelegate 调用），看系统到底传的是哪个窗口
    func logOrientationQuery(window: UIWindow?, answer: UIInterfaceOrientationMask) {
        let kind: String
        if let window {
            kind = (window is PlayerWindow) ? "PlayerWindow" : String(describing: type(of: window))
        } else {
            kind = "nil"
        }
        let summary = "\(kind)->\(Self.name(answer))"
        debug("询问 \(kind) → \(Self.name(answer))")
        if summary != lastLoggedQuery {
            lastLoggedQuery = summary
            DebugLog.shared.recordOrientation("query", summary)
        }
    }

    /// 附在「复制播放诊断信息」后面的播放器窗口记录
    var diagnostics: String {
        var parts: [String] = []
        if !log.isEmpty { parts.append("[播放器窗口]\n" + log.joined(separator: "\n")) }
        if !closeLog.isEmpty { parts.append("[上次横屏关闭]\n" + closeLog.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    /// 打开后 15 秒内每 0.1 秒看一眼主线程：被占住超过 0.25 秒就记一笔，排查「打开就卡住」用
    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task.detached(priority: .utility) { [weak self] in
            let end = Date().addingTimeInterval(15)
            while !Task.isCancelled, Date() < end {
                try? await Task.sleep(nanoseconds: 100_000_000)
                let sent = Date()
                await MainActor.run { }
                let blocked = Date().timeIntervalSince(sent)
                if blocked > 0.25 {
                    await self?.debug("主线程卡了 \(Int(blocked * 1000)) 毫秒")
                }
            }
        }
    }

    /// 播放页把加载进度（拿到播放地址等）记进同一份诊断，方便和转屏时间对照
    func note(_ text: String) {
        guard window != nil || inWindowSessionActive else { return }
        debug(text)
    }

    private func debug(_ text: String) {
        let line = String(format: "%5.2fs ", Date().timeIntervalSince(presentedAt)) + text
        // 系统反复询问支持方向时同一句会连着出现很多次，只记一次
        if log.last.map({ $0.dropFirst(7) == line.dropFirst(7) }) != true {
            log.append(line)
            if log.count > 60 { log.removeFirst(log.count - 60) }
        }
        pendingDebug.append(text)
        if pendingDebug.count > 8 { pendingDebug.removeFirst() }
        guard Self.showsDebugLabel, let window else { return }
        debugLines = pendingDebug
        let label: UILabel
        if let existing = debugLabel { label = existing } else {
            label = UILabel()
            label.numberOfLines = 0
            label.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
            label.textColor = .yellow
            label.backgroundColor = UIColor.black.withAlphaComponent(0.5)
            label.isUserInteractionEnabled = false
            window.addSubview(label)
            debugLabel = label
        }
        label.text = debugLines.joined(separator: "\n")
        label.accessibilityIdentifier = "player.debug"
        label.accessibilityLabel = label.text
        let width = min(window.bounds.width - 120, 320)
        let size = label.sizeThatFits(CGSize(width: width, height: 200))
        label.frame = CGRect(x: 60, y: 4, width: width, height: size.height)
        window.bringSubviewToFront(label)
    }

    /// 更新当前窗口根视图（当 `playerWindow(item:)` 原地替换非空 item 时避免重建整个窗口）
    func updateRoot(_ root: AnyView, token: UUID) {
        guard self.token == token, let host else { return }
        host.rootView = root
    }

    /// 手机现在往哪边横放，界面就转向哪边（设备的 landscapeLeft 对应界面的 landscapeRight）；
    /// 竖着拿时默认 landscapeRight。
    private static func preferredLandscape() -> UIInterfaceOrientationMask {
        switch UIDevice.current.orientation {
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        default: return .landscapeRight
        }
    }
}

// MARK: - SwiftUI 入口

private struct DismissPlayerWindowKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// 播放页关闭自己时调用；在独立窗口里没有 `dismiss`
    var dismissPlayerWindow: (() -> Void)? {
        get { self[DismissPlayerWindowKey.self] }
        set { self[DismissPlayerWindowKey.self] = newValue }
    }
}

/// 纯 UIKit 旋转容器（零 SwiftUI .rotationEffect，零新增非弱 SwiftUICore 符号）。
/// 当系统/宿主拒绝真实转屏（Code=101）时，仅对纯 UIView 隔离层 rotationStageView 施加
/// CGAffineTransform(rotationAngle: ±π/2) 与横屏 bounds (H×W)，保持 hostingController.view
/// 始终 transform == .identity 且 frame == bounds，避免 _UIHostingView 安全区与子 Representable 失步。
final class PlayerRotatableContainerViewController: UIViewController {
    private let rotationStageView = UIView()
    private let hostingController: UIHostingController<AnyView>
    private var pseudoAngle: CGFloat = 0
    private var cancellable: AnyCancellable?
    private var lastPublishedInsets = EdgeInsets()
    private var lastLoggedLayout = ""

    init(rootView: AnyView) {
        self.hostingController = UIHostingController(rootView: rootView)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var childForStatusBarHidden: UIViewController? { hostingController }
    override var childForStatusBarStyle: UIViewController? { hostingController }
    override var childForHomeIndicatorAutoHidden: UIViewController? { hostingController }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { hostingController }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.clipsToBounds = true
        viewRespectsSystemMinimumLayoutMargins = false

        // 1. 中间纯 UIView 隔离层：唯一承载 CGAffineTransform(rotationAngle:) 的节点
        rotationStageView.backgroundColor = .black
        rotationStageView.clipsToBounds = true
        rotationStageView.translatesAutoresizingMaskIntoConstraints = true
        rotationStageView.autoresizingMask = []
        rotationStageView.insetsLayoutMarginsFromSafeArea = false
        view.addSubview(rotationStageView)

        // 2. hostingController.view 始终保持 transform == .identity，且 frame == bounds == rotationStageView.bounds
        addChild(hostingController)
        hostingController.view.backgroundColor = .clear
        hostingController.view.translatesAutoresizingMaskIntoConstraints = true
        hostingController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostingController.view.insetsLayoutMarginsFromSafeArea = false
        hostingController.viewRespectsSystemMinimumLayoutMargins = false
        rotationStageView.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)

        pseudoAngle = PlayerOrientationState.shared.pseudoAngle
        cancellable = PlayerOrientationState.shared.$pseudoAngle
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newAngle in
                self?.setPseudoAngle(newAngle, animated: true)
            }
    }

    func updateRootView(_ rootView: AnyView, userInterfaceStyle: UIUserInterfaceStyle) {
        if hostingController.overrideUserInterfaceStyle != userInterfaceStyle {
            hostingController.overrideUserInterfaceStyle = userInterfaceStyle
        }
        hostingController.rootView = rootView
    }

    private func setPseudoAngle(_ angle: CGFloat, animated: Bool) {
        guard abs(angle - pseudoAngle) > 0.01 else { return }
        if view.bounds.width > view.bounds.height && abs(angle) > 0.01 {
            pseudoAngle = 0
            DispatchQueue.main.async { PlayerOrientation.clearPseudoLandscapeIfNeeded() }
            return
        }
        pseudoAngle = angle
        publishRotatedSafeAreaIfNeeded()

        let applyTransformAndBounds = {
            self.layoutHostedView()
            self.rotationStageView.layoutIfNeeded()
            self.hostingController.view.layoutIfNeeded()
        }
        if animated && view.window != nil && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: 0.25,
                delay: 0,
                options: [.curveEaseInOut, .allowUserInteraction],
                animations: {
                    applyTransformAndBounds()
                },
                completion: { [weak self] _ in
                    // 动画落定后补一次非动画布局同步，确保 SwiftUI 异步提交后的 PlayerVideoViewController 拿到最终 H×W bounds
                    guard let self else { return }
                    self.layoutHostedView()
                    self.hostingController.view.setNeedsLayout()
                    self.hostingController.view.layoutIfNeeded()
                    self.logLayoutSnapshot("settled")
                }
            )
        } else {
            applyTransformAndBounds()
            logLayoutSnapshot("immediate")
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // 核心不变量：一旦真实窗口尺寸已经横屏，同步清零 UIKit 旋转，数学上杜绝 90°+90° 双重旋转
        let isRealLandscape = view.bounds.width > view.bounds.height
        if isRealLandscape && abs(pseudoAngle) > 0.01 {
            pseudoAngle = 0
            DispatchQueue.main.async { PlayerOrientation.clearPseudoLandscapeIfNeeded() }
        }
        layoutHostedView()
        publishRotatedSafeAreaIfNeeded()
        logLayoutSnapshot("layout")
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updatePseudoSafeAreaNegation()
        publishRotatedSafeAreaIfNeeded()
    }

    private func layoutHostedView() {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let isPseudo = abs(pseudoAngle) > 0.01 && size.width <= size.height
        let targetSize = isPseudo ? CGSize(width: size.height, height: size.width) : size

        // 仅对纯 UIView 隔离层做旋转与 bounds/center 定位
        rotationStageView.bounds = CGRect(origin: .zero, size: targetSize)
        rotationStageView.center = CGPoint(x: size.width / 2, y: size.height / 2)
        rotationStageView.transform = isPseudo ? CGAffineTransform(rotationAngle: pseudoAngle) : .identity

        // hostingController.view 永远无旋转变换：transform == .identity 且 frame == bounds == (0, 0, targetSize)
        if !hostingController.view.transform.isIdentity {
            hostingController.view.transform = .identity
        }
        let targetFrame = CGRect(origin: .zero, size: targetSize)
        if hostingController.view.frame != targetFrame {
            hostingController.view.frame = targetFrame
        }

        updatePseudoSafeAreaNegation()
    }

    /// 抵消 UIKit 沿父 VC 链透传到子 hostingController 的残余安全区（伪横屏安全区由 pseudoSafeAreaInsets 精确提供；
    /// 使用 UIKit iOS 11+ 原生 additionalSafeAreaInsets，避免引入 iOS 16.4+ SwiftUI safeAreaRegions 非弱符号）
    private func updatePseudoSafeAreaNegation() {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let isPseudo = abs(pseudoAngle) > 0.01 && size.width <= size.height
        if isPseudo {
            let parentSafe = hostingController.view.safeAreaInsets
            let currentAdd = hostingController.additionalSafeAreaInsets
            let inherited = UIEdgeInsets(
                top: max(0, parentSafe.top - currentAdd.top),
                left: max(0, parentSafe.left - currentAdd.left),
                bottom: max(0, parentSafe.bottom - currentAdd.bottom),
                right: max(0, parentSafe.right - currentAdd.right)
            )
            let negate = UIEdgeInsets(
                top: inherited.top > 0 ? -inherited.top : 0,
                left: inherited.left > 0 ? -inherited.left : 0,
                bottom: inherited.bottom > 0 ? -inherited.bottom : 0,
                right: inherited.right > 0 ? -inherited.right : 0
            )
            if abs(currentAdd.top - negate.top) > 0.5 || abs(currentAdd.left - negate.left) > 0.5
                || abs(currentAdd.bottom - negate.bottom) > 0.5 || abs(currentAdd.right - negate.right) > 0.5 {
                hostingController.additionalSafeAreaInsets = negate
            }
        } else if hostingController.additionalSafeAreaInsets != .zero {
            hostingController.additionalSafeAreaInsets = .zero
        }
    }

    private func logLayoutSnapshot(_ tag: String) {
        let v = view.bounds.size
        let s = rotationStageView.bounds.size
        let h = hostingController.view.bounds.size
        let hf = hostingController.view.frame.size
        let msg = "\(tag) angle=\(Int((pseudoAngle * 180 / .pi).rounded())) vc=\(Int(v.width))x\(Int(v.height)) stage=\(Int(s.width))x\(Int(s.height)) hostB=\(Int(h.width))x\(Int(h.height)) hostF=\(Int(hf.width))x\(Int(hf.height)) hostId=\(hostingController.view.transform.isIdentity)"
        guard msg != lastLoggedLayout else { return }
        lastLoggedLayout = msg
        DebugLog.shared.recordOrientation("layout", msg)
    }

    /// 计算容器在屏幕/窗口中的有效安全区，并按 pseudoAngle (+90°/-90°) 旋转映射给 SwiftUI 布局层
    private func publishRotatedSafeAreaIfNeeded() {
        let isPseudo = abs(pseudoAngle) > 0.01 && view.bounds.width <= view.bounds.height
        guard isPseudo else {
            lastPublishedInsets = EdgeInsets()
            return
        }
        let base = effectiveBaseSafeArea()
        let mapped: EdgeInsets
        if pseudoAngle < 0 {
            // -90°（逆时针，landscapeLeft）：原 top(灵动岛)→trailing，原 bottom(Home条)→leading
            mapped = EdgeInsets(top: base.left, leading: base.bottom, bottom: base.right, trailing: base.top)
        } else {
            // +90°（顺时针，landscapeRight）：原 top(灵动岛)→leading，原 bottom(Home条)→trailing
            mapped = EdgeInsets(top: base.right, leading: base.top, bottom: base.left, trailing: base.bottom)
        }
        let changed = abs(mapped.top - lastPublishedInsets.top) > 0.5
            || abs(mapped.leading - lastPublishedInsets.leading) > 0.5
            || abs(mapped.bottom - lastPublishedInsets.bottom) > 0.5
            || abs(mapped.trailing - lastPublishedInsets.trailing) > 0.5
        guard changed else { return }
        lastPublishedInsets = mapped
        DispatchQueue.main.async {
            PlayerOrientationState.shared.pseudoSafeAreaInsets = mapped
        }
    }

    /// 若容器本身 safeAreaInsets 为 0（例如被 SwiftUI ignoresSafeArea 吞掉），则从 window.safeAreaInsets 按实际交集回推
    private func effectiveBaseSafeArea() -> UIEdgeInsets {
        let own = view.safeAreaInsets
        if own.top > 0 || own.bottom > 0 || own.left > 0 || own.right > 0 { return own }
        guard let window = view.window else { return .zero }
        let frameInWindow = view.convert(view.bounds, to: window)
        let wBounds = window.bounds
        let wSafe = window.safeAreaInsets
        return UIEdgeInsets(
            top: max(0, wSafe.top - frameInWindow.minY),
            left: max(0, wSafe.left - frameInWindow.minX),
            bottom: max(0, wSafe.bottom - (wBounds.maxY - frameInWindow.maxY)),
            right: max(0, wSafe.right - (wBounds.maxX - frameInWindow.maxX))
        )
    }
}

private struct PlayerRotatableContainer: UIViewControllerRepresentable {
    let rootView: AnyView
    let colorScheme: ColorScheme

    func makeUIViewController(context: Context) -> PlayerRotatableContainerViewController {
        let vc = PlayerRotatableContainerViewController(rootView: rootView)
        vc.updateRootView(rootView, userInterfaceStyle: colorScheme == .light ? .light : .dark)
        return vc
    }

    func updateUIViewController(_ uiViewController: PlayerRotatableContainerViewController, context: Context) {
        uiViewController.updateRootView(rootView, userInterfaceStyle: colorScheme == .light ? .light : .dark)
    }
}

/// 独立轻量观察者：仅负责同步外层 fullScreenCover 的状态栏 / 底边手势 / Home 条，
/// 避免每次 orientationState（pseudoAngle / pseudoSafeAreaInsets / hidesSystemOverlays）更新都触发
/// PlayerRotatableContainer.updateUIViewController 重建 AnyView 并覆写 hostingController.rootView。
private struct PlayerSystemChromeBridge: View {
    @ObservedObject private var orientationState = PlayerOrientationState.shared

    var body: some View {
        Color.clear
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .statusBarHidden(orientationState.isFullscreenChrome)
            .defersSystemGestures(on: orientationState.isFullscreenChrome ? .bottom : [])
            .persistentSystemOverlays(orientationState.hidesSystemOverlays ? .hidden : .automatic)
    }
}

private struct PlayerFullScreenCoverContent<Inner: View>: View {
    let landscape: Bool?
    let inner: () -> Inner
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var hostScheme

    init(landscape: Bool?, @ViewBuilder inner: @escaping () -> Inner) {
        self.landscape = landscape
        self.inner = inner
    }

    var body: some View {
        ZStack {
            PlayerRotatableContainer(
                rootView: AnyView(
                    inner()
                        .hudHost(.player)
                        .environment(\.colorScheme, hostScheme)
                        // 显式桥接外层 fullScreenCover 的 dismiss，使 LocalPlayerView.closePlayer() 正常关闭
                        .environment(\.dismissPlayerWindow, { dismiss() })
                ),
                colorScheme: hostScheme
            )
            .ignoresSafeArea()

            // 把状态栏 / 底边手势延迟 / Home 指示条同步隔离在独立兄弟视图上
            PlayerSystemChromeBridge()
        }
        .onAppear {
            PlayerWindowController.shared.enterInWindowPlayback(
                landscape: landscape ?? PlayerWindowController.startsInLandscape
            )
        }
        .onDisappear {
            PlayerWindowController.shared.exitInWindowPlayback()
        }
    }
}

private struct PlayerWindowModifier<Root: View>: ViewModifier {
    @Binding var isPresented: Bool
    /// 配合 `playerWindow(item:)` 使用：非空 item 原地替换时同步更新窗口根视图
    var itemID: AnyHashable? = nil
    /// nil = 按全局默认（直接横屏）
    var landscape: Bool? = nil
    let root: () -> Root
    /// 这个入口弹出的窗口的标记；关闭时只关自己弹出的那个
    @State private var token: UUID?

    func body(content: Content) -> some View {
        if PlayerWindowController.usesFullScreenCover {
            content
                .fullScreenCover(isPresented: $isPresented) {
                    PlayerFullScreenCoverContent(landscape: landscape) {
                        root()
                    }
                }
        } else {
            content
                .onChange(of: isPresented) { show in
                    if show {
                        present()
                    } else if let token {
                        PlayerWindowController.shared.dismiss(token: token)
                        self.token = nil
                    }
                }
                .onChange(of: itemID) { newID in
                    guard isPresented, newID != nil, let token,
                          PlayerWindowController.shared.isShowing(token) else { return }
                    let view = wrappedRoot(presentationToken: token, binding: $isPresented)
                    PlayerWindowController.shared.updateRoot(AnyView(view), token: token)
                }
                .onAppear { if isPresented { present() } }
        }
    }

    private func wrappedRoot(presentationToken: UUID, binding: Binding<Bool>) -> some View {
        root()
            // 播放窗口是独立窗口：全局 HUD 提示在播放时落到画面顶部（深色）
            .hudHost(.player)
            .environment(\.dismissPlayerWindow, {
                // 先复位绑定状态再直接关闭独立窗口：不依赖宿主页面（主窗口藏着、在横向分页的屏外）及时收到 onChange，
                // 主窗口放回来时 onAppear 也不会再把播放器弹出来。
                binding.wrappedValue = false
                PlayerWindowController.shared.dismiss(token: presentationToken)
            })
    }

    private func present() {
        // 页面重新出现时自己的窗口还开着，不要重新弹一个（会把正在播的视频从头再开）
        if let token, PlayerWindowController.shared.isShowing(token) { return }
        let binding = $isPresented
        let presentationToken = UUID()
        let view = wrappedRoot(presentationToken: presentationToken, binding: binding)
        token = PlayerWindowController.shared.present(
            AnyView(view),
            token: presentationToken,
            landscape: landscape ?? PlayerWindowController.startsInLandscape,
            onDismissed: { binding.wrappedValue = false }
        )
    }
}

extension View {
    /// 代替 `fullScreenCover(isPresented:)`：把播放器放进独立窗口里横屏播放
    func playerWindow<Root: View>(isPresented: Binding<Bool>, landscape: Bool? = nil,
                                  @ViewBuilder content: @escaping () -> Root) -> some View {
        modifier(PlayerWindowModifier(isPresented: isPresented, landscape: landscape, root: content))
    }

    /// 代替 `fullScreenCover(item:)`
    @ViewBuilder
    func playerWindow<Item: Identifiable, Root: View>(item: Binding<Item?>, landscape: Bool? = nil,
                                                      @ViewBuilder content: @escaping (Item) -> Root) -> some View {
        if PlayerWindowController.usesFullScreenCover {
            fullScreenCover(item: item) { value in
                PlayerFullScreenCoverContent(landscape: landscape) {
                    content(value)
                }
            }
        } else {
            modifier(
                PlayerWindowModifier(
                    isPresented: Binding(
                        get: { item.wrappedValue != nil },
                        set: { if !$0 { item.wrappedValue = nil } }
                    ),
                    itemID: item.wrappedValue.map { AnyHashable($0.id) },
                    landscape: landscape,
                    root: {
                        item.wrappedValue.map(content)
                    }
                )
            )
        }
    }
}
