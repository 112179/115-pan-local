# v1.11.1 在 Gnoix 容器（iOS 18.5）无法横屏：根因诊断与最小修复方案

> **分析基线**：仓库 `pan115-opt`（`115-pan-local`），HEAD = `aad5e6b`（`v1.11.1`），对照基线 `6b8e289`（`v1.10.9` 可横屏版本）  
> **目标环境**：iPhone · iOS 18.5 · Gnoix 免 JIT 容器  
> **文档性质**：只读诊断与架构补丁方案（不修改任何业务源码；优先保留 HPlayer 整套播放器与独立 `PlayerWindow`，不动播放页 UI）

---

## 一、根因判断（带文件与行号）

### 一句话结论

v1.11.1 移植 HPlayer 独立 `PlayerWindow` 并在 Wave 1B（`e2bb5c5`）删除旧 `PlayerOrientation` 后，把 `AppDelegate.orientationLock` 改为**只读常量 `.portrait`**，且方向代理**仅对 `window is PlayerWindow` 或 `window == nil` 返回横屏**；在 Gnoix 容器中，宿主代理或场景仲裁向 `AppDelegate` 传入**主窗口/宿主窗口（非 `PlayerWindow` 且非 `nil`）**时一律命中 `.portrait`，叠加 `PlayerWindowController` 只刷新自身 `host` 而漏刷全场景 VC 链，导致场景允许方向交集为空、`requestGeometryUpdate` 被系统/宿主拒绝且设备物理横放同样被锁死竖屏。

### 1. v1.10.9（可横屏）vs v1.11.1（被锁竖屏）机制对照

| 维度 | v1.10.9（`6b8e289`，Gnoix 可横屏） | v1.11.1（`aad5e6b`，Gnoix 锁竖屏） | 在 Gnoix iOS 18.5 下的实际后果 |
| :--- | :--- | :--- | :--- |
| **`AppDelegate.orientationLock`** | `static var = .portrait`，进入/切横屏动态改为 `.allButUpsideDown` / `.landscapeRight`（`6b8e289:Sources/AppDelegate.swift:6,112`） | `static let = .portrait` 只读锁死（`Sources/AppDelegate.swift:7`） | 非 `PlayerWindow` 窗口永无可能返回横屏 |
| **`supportedInterfaceOrientationsFor:`** | 不区分 `window`，无条件返回 `AppDelegate.orientationLock`（`6b8e289:Sources/AppDelegate.swift:8-11`） | 仅 `window is PlayerWindow` 或 `window == nil` 返回 `allowedOrientations`，其余返回 `.portrait`（`Sources/AppDelegate.swift:9-19`） | Gnoix 传入宿主窗或原主 `UIWindow` → 直接返回 `.portrait` → 横屏交集为空 |
| **VC 方向缓存刷新** | `refreshControllers(in:)` 遍历 `scene.windows` 全量窗口及 `rootVC → nav/tab → presentedVC` 链（`6b8e289:Sources/AppDelegate.swift:220-236`） | 仅调 `host?.setNeedsUpdateOfSupportedInterfaceOrientations()`（`Sources/HPlayer/PlayerWindow.swift:592`） | 主窗/宿主窗 `rootViewController` 方向缓存从未失效，UIKit 不重新触发旋转仲裁 |
| **隐藏主窗范围** | 无需藏窗（`fullScreenCover` 在主窗内呈现） | `hideMain(in:)` 只藏 `mainWindow(in:)` 命中的 1 个 `.normal` 窗口（`Sources/HPlayer/PlayerWindow.swift:189-192,281-287`） | Gnoix 多窗环境下漏藏其他可见窗，或误藏宿主窗 |
| **重试与兜底** | `apply` 失败/0.5s 核对重试前重刷全窗 VC（`6b8e289:Sources/AppDelegate.swift:174-202`） | 9 次重试只重复同一单向 `requestGeometryUpdate`，无宽掩码升级与 KVC 兜底（`Sources/HPlayer/PlayerWindow.swift:589-619`） | 首轮被拒后 9 次全部撞同一堵墙，1.8s 后被迫按竖屏 `reveal()` |

```mermaid
flowchart TD
    A["点击播放 / 点击横屏按钮"] --> B["PlayerWindowController.present / setLandscape"]
    B --> C["hideMain 仅藏 1 个 .normal 窗口"]
    C --> D["host?.setNeedsUpdateOfSupportedInterfaceOrientations()"]
    D --> E["scene.requestGeometryUpdate(.landscapeRight)"]
    E --> F["UIKit / Gnoix 宿主查询 AppDelegate.supportedInterfaceOrientationsFor(window)"]
    F --> G{"传入的 window 是什么?"}
    G -->|"PlayerWindow 或 nil"| H["返回 .landscape"]
    G -->|"主窗 UIWindow / Gnoix 宿主窗"| I["落入 Sources/AppDelegate.swift:18\n返回只读 .portrait"]
    I --> J["允许方向交集为空\nrequestGeometryUpdate 被拒绝/忽略"]
    J --> K["attempt == 2 (约 1.8s) 兜底 reveal()\n以竖屏显示播放页"]
    K --> L["用户再点横屏按钮 -> 重复 B..J\n仍被锁死竖屏"]
```

### 2. 逐条根因拆解

#### 根因 1（核心致命主因）：`AppDelegate` 对非 `PlayerWindow` 窗口硬编码返回只读 `.portrait`
- **位置**：`Sources/AppDelegate.swift:6-19`
  ```swift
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
      return AppDelegate.orientationLock // ← 永远是 .portrait
  }
  ```
- **为什么在 Gnoix 必现锁竖屏**：
  1. Gnoix 免 JIT 容器通过宿主进程加载客态二进制并代理/转发 `UIApplicationDelegate`。宿主在拦截或转发 `application(_:supportedInterfaceOrientationsFor:)` 时，常传入**宿主容器窗口或客态初始主 `UIWindow`**，而非客态运行时动态新建的 `PlayerWindow` 子类，也不是 `nil`。
  2. 即便在 iOS 16–18.5 原生 UIKit 场景仲裁中，只要 `scene.windows` 里存在任一非 `PlayerWindow` 窗口被查询（例如 `hiddenMain` 仍被纳入查询、Gnoix 浮窗/手势壳窗、`UITextEffectsWindow` 等），第 18 行就会返回 `.portrait`。
  3. UIKit 计算目标方向（`.landscapeRight` / `.landscapeLeft`）与代理返回值（`.portrait`）的交集为空，直接拒绝 `scene.requestGeometryUpdate`，同时物理旋转也被彻底锁死。
  4. `Sources/HPlayer/PlayerWindow.swift:131` 原注释其实已印证该机制：*"系统校验「支持的方向」时会把[主窗口]也算进去，它只支持竖屏，横屏请求就被拒绝"*。HPlayer 原设计寄希望于「把唯一主窗设为 `isHidden = true` 就不会被查询」，该假设在 Gnoix 容器环境下直接失效。

#### 根因 2（高优先级叠加）：仅刷新 `PlayerHostingController`，漏刷 `scene.windows` 全量 VC 链
- **位置**：`Sources/HPlayer/PlayerWindow.swift:592`（`attemptOrientation`）与 `411`（`beginExit`）
  ```swift
  host?.setNeedsUpdateOfSupportedInterfaceOrientations()
  target.makeKey()
  ```
- **影响**：
  - 对比 v1.10.9（`6b8e289:Sources/AppDelegate.swift:220-236`），旧版 `refreshControllers(in:)` 遍历 `scene.windows` 的全部窗口及其 `rootViewController → nav/tab → presentedViewController` 调用 `setNeedsUpdateOfSupportedInterfaceOrientations()`。
  - 在 Gnoix 容器中，若场景方向决策挂在宿主/主窗口的 `rootViewController` 上，只调用客态 `PlayerWindow.rootViewController`（`host`）的刷新不会令主窗/宿主窗缓存失效，导致 UIKit 根本不重查或直接按缓存的 `.portrait` 驳回。
  - 此外，当 `supportedInterfaceOrientations` 仅返回 `.landscape`（不含 `.portrait`）时，对全场景 VC 调 `setNeedsUpdateOfSupportedInterfaceOrientations()` 本身就会触发 UIKit 强制纠偏旋转（即使 `requestGeometryUpdate` 受宿主限制也能生效）；漏刷全窗 VC 让这一保底机制完全失效。

#### 根因 3（次要叠加）：`hideMain(in:)` 只隐藏单个 `.normal` 窗口，在容器多窗环境下脆弱
- **位置**：`Sources/HPlayer/PlayerWindow.swift:189-192`（`mainWindow(in:)`）、`281-287`（`hideMain(in:)`）
- **影响**：`scene?.windows.first { !($0 is PlayerWindow) && $0.windowLevel == .normal && !$0.isHidden }` 仅取第一个窗口并存入单槽位 `hiddenMain`。在 Gnoix 容器中，若 `scene.windows` 存在多个 `.normal` 窗口（宿主壳窗 + 客态 SwiftUI 主窗），可能只隐藏了其中一个，残留窗口仍触发根因 1；若 `.first` 恰好是宿主窗，隐藏宿主窗还可能导致容器手势/窗口仲裁异常。

#### 根因 4（重试策略与边界缺陷 + 用户操作复现链路）
- **位置**：
  - `Sources/HPlayer/PlayerWindow.swift:273-279`（`setLandscape`）：缺少连点防抖，且只修改 `window.allowedOrientations`，不联动 `AppDelegate.orientationLock`。
  - `Sources/HPlayer/PlayerWindow.swift:589-619`（`attemptOrientation`）：
    1. 9 次重试只发完全相同的单向 `scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))`，缺少「升级为 `.landscape` 宽掩码」和「守卫 KVC 兜底」。
    2. 第 606–608 行存在静默提前结束边界：
       ```swift
       let landscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
       if landscape == wantLandscape { self.revealWhenReady(); return }
       ```
       若某轮 `effectiveGeometry` 已报横屏但 `target.bounds` 尚未完成尺寸更新（`width < height`），`revealWhenReady()`（Line 561–565）会直接跳过 `reveal()`，而外层却立即 `return` 停止后续检查，只能干等 3 秒 `revealTask` 兜底。
  - **用户复现路径闭环**：
    1. 点播放 → `present(landscape: true)` → 头 3 次（约 1.8s）全被根因 1/2 拒绝 → Line 610–613 执行 `reveal()` 按竖屏显示播放页；
    2. `PlaybackControlsView.swift:371,448` 读取 `full.size.width > full.size.height` 为 `false`，页面进入竖屏小窗态；
    3. 用户点击右下角「横屏」按钮（`PlaybackControlsView.swift:2022` → `4142` `toggleOrientation` → `PlayerWindowController.shared.setLandscape(true)`）→ 重复命中根因 1/2，设备纹丝不动；
    4. 用户再点「画面比例」（`PlaybackControlsView.swift:636` / 竖屏快捷栏 `quickMenu = .aspect`）→ 该按钮只切换 mpv 的 `VideoAspect`（适应/填充/拉伸/16:9/4:3/2.35:1），本身不会触发转屏，因此在竖屏小窗里依然停留在竖屏。

#### 根因 5（诊断盲区）：`logOrientationQuery` 已写未接，现场无法直接看到宿主传入的窗口类型
- **位置**：`Sources/HPlayer/PlayerWindow.swift:641-645` 定义了 `logOrientationQuery(window:answer:)`（注释明确写着「AppDelegate 调用，看系统到底传的是哪个窗口」），但 `Sources/AppDelegate.swift:9-19` **从未调用**；同时 `PlayerWindowController` 也未写入已有的 `DebugLog.shared.recordOrientation`（`Sources/Debug/DebugLog.swift:268`），导致 App 内「日志查询」页与「复制播放诊断信息」均缺失 `AppDelegate` 实参窗口类型。

#### 已核查并排除的因素（非本次根因）
1. **`Support/Info-xtool.plist:23-34`**：`UISupportedInterfaceOrientations` 已完整包含 `Portrait`、`LandscapeLeft`、`LandscapeRight`，`UIBackgroundModes` 含 `audio`，与 v1.10.9 完全一致。
2. **`Sources/HPlayer/PlaybackControlsView.swift:371,448-456,475-477`**：横竖屏布局纯粹由 `GeometryReader` 尺寸 `full.size.width > full.size.height` 驱动；`.statusBarHidden(isLandscapeWindow)` 与 `.defersSystemGestures(on: isLandscapeWindow ? .bottom : [])`（Wave 1B 已从 `.all` 修正为 `.bottom`）均不阻止旋转。
3. **`Sources/LocalPlayerView.swift:19-20,246,268,383-387`**：不干涉方向锁定；`needsRevealHold` / `waitUntilRevealed()` 仅在独立窗未淡入前挂起，且已内置 `dismissPlayerWindow ?? dismiss` 双退出路径。
4. **`Sources/HPlayer/PlaybackController.swift:3043-3078`**：`PlayerVideoViewController` 通过标准 `viewWillTransition(to:with:)` 与 `PlayerVideoGeometry` 适配尺寸变化，不锁方向、不强依赖 `PlayerWindow`。

---

## 二、最小可靠补丁方案（Plan A：保留 HPlayer 与独立 `PlayerWindow`，不动播放页 UI）

### 设计原则
1. **双保险机制**：恢复动态 `AppDelegate.orientationLock` + 活跃播放器期间对**任意 `window` 参数**统一返回播放器允许方向 + 全场景 `scene.windows` VC 链刷新 + `requestGeometryUpdate`（宽掩码升级）+ 失败后守卫 KVC 兜底。
2. **不依赖容器环境变量猜测**：上述双保险对原生 iOS 18.5 与 Gnoix 容器同样安全（还能顺带修复原生 iOS 18.5 刚进播放页头 1–2 秒偶发被拒转屏的问题），无需仅限 `RuntimeEnvironment.isContainer` 才生效。
3. **零播放页 UI 改动**：`PlaybackControlsView.swift`、`LocalPlayerView.swift`、`BrowserView.swift`、`Support/Info-xtool.plist` 在 Plan A 中**全部保持零改动**。
4. **严格方向回收不泄漏**：退出横屏时先将 `orientationLock` 与 `allowedOrientations` 设回 `.portrait` 并在黑屏下完成竖屏旋转，再 `restoreMain()`，确保首页绝不出现横屏错位。

### 改动清单（仅改 2 个文件）

---

#### 文件 1：`Sources/AppDelegate.swift`（Lines 5–19）

**修改要点**：
1. `static let orientationLock` 改回 `static var orientationLock: UIInterfaceOrientationMask = .portrait`。
2. `application(_:supportedInterfaceOrientationsFor:)` 优先级调整为：
   - 若 `window is PlayerWindow` → 返回 `player.allowedOrientations`；
   - **否则只要 `PlayerWindowController.shared.window ?? PlayerWindowController.shared.exitingWindow` 非空** → 无论传入的是 `nil`、主窗还是 Gnoix 宿主窗，**统一返回 `active.allowedOrientations`**（与 `AppDelegate.orientationLock` 保持同步）；
   - 无活跃播放器窗口时 → 返回 `AppDelegate.orientationLock`（平时为 `.portrait`；也同时兼容 Plan B 的 `fullScreenCover` 全局锁）。
3. 接入 `PlayerWindowController.shared.logOrientationQuery(window: window, answer: answer)`，打通诊断。

**目标伪代码**：
```swift
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// 平时锁定竖屏；播放期间由 PlayerWindowController（或容器降级路径）动态同步为目标方向掩码。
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
    // application(_:open:options:) 保持不变
}
```

---

#### 文件 2：`Sources/HPlayer/PlayerWindow.swift`

涉及 6 个局部改动点（保持 `PlayerWindow` / `PlayerHostingController` / `PlayerExitController` 外观与动画节奏不变）：

##### 2.1 方向同步与全场景 VC 刷新工具（新增在 `PlayerWindowController` 内部，约 Line 575 附近）
移植 v1.10.9 已在 Gnoix 验证通过的 `refreshAllControllers(in:)`，并统一封装 `syncOrientationLock(_:in:)`：

```swift
/// 连点防抖：旋转动画期间 0.4s 内重复点横竖屏按钮只认最新一次/防止来回错乱
private var lastManualToggleAt = Date.distantPast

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
```

##### 2.2 全生命周期同步 `AppDelegate.orientationLock`
- **`present(_:token:landscape:onDismissed:)`（Lines 211–268）**：
  - `guard let scene = activeScene()` 失败分支（Line 212–216）：补 `AppDelegate.orientationLock = .portrait`。
  - 创建 `player` 并设 `player.allowedOrientations = landscape ? .landscape : .portrait`（Line 233）后，立刻执行：
    ```swift
    AppDelegate.orientationLock = player.allowedOrientations
    refreshAllControllers(in: scene)
    ```
    （注意：仍在 `hideMain(in: scene)` 之后、80ms 后 `requestOrientation` 之前执行，主窗已隐藏不会闪横屏。）
- **`setLandscape(_ landscape: Bool)`（Lines 273–279）**：
  - 增加 0.35–0.40s 防抖（避免转屏中连点来回弹跳）；
  - 同步更新 `window.allowedOrientations` 与 `AppDelegate.orientationLock` 并刷新全场景 VC：
    ```swift
    func setLandscape(_ landscape: Bool) {
        guard let window, !closing, let scene = window.windowScene else { return }
        let now = Date()
        guard now.timeIntervalSince(lastManualToggleAt) > 0.35 else { return }
        lastManualToggleAt = now

        if landscape { hideMain(in: scene) }
        let allowed: UIInterfaceOrientationMask = landscape ? .landscape : .portrait
        window.allowedOrientations = allowed
        AppDelegate.orientationLock = allowed
        refreshAllControllers(in: scene)
        requestOrientation(landscape ? Self.preferredLandscape() : .portrait, in: scene)
    }
    ```
- **`dismiss(replacing:)` 非横屏退场路径（Lines 369–374）**：
  - 在 `removeWindow(player)` + `restoreMain()` 后：
    ```swift
    AppDelegate.orientationLock = .portrait
    if let scene { refreshAllControllers(in: scene) }
    main?.makeKey()
    scene?.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
    ```
- **`beginExit(_:in:cutAt:)`（Lines 408–417）**：
  - 在 `player.allowedOrientations = .portrait`、`exit.orientations = .portrait` 同处补：
    ```swift
    AppDelegate.orientationLock = .portrait
    refreshAllControllers(in: scene)
    ```
    （替换原第 411 行仅 `exit.setNeedsUpdateOfSupportedInterfaceOrientations()`）。
- **`finishExit(by:)`（Lines 451–463）**：
  - 确认 `AppDelegate.orientationLock = .portrait`；`UIView.performWithoutAnimation` 内把第 455 行改为 `if let scene { refreshAllControllers(in: scene) }`；若场景仍是横屏，补发 `requestGeometryUpdate(.portrait)` 并在失败时执行一次守卫 KVC 兜底回竖屏。

##### 2.3 优化 `mainWindow(in:)` 选窗精度（Lines 189–192）
避免在 Gnoix 多窗场景下把宿主覆盖窗口误判为主窗口隐藏：
```swift
private func mainWindow(in scene: UIWindowScene?) -> UIWindow? {
    let candidates = scene?.windows.filter { !($0 is PlayerWindow) && $0.windowLevel == .normal } ?? []
    // 优先选 SwiftUI 宿主窗口或当前 keyWindow，避免误选 Gnoix 容器的辅助/浮层窗口
    return candidates.first { !$0.isHidden && $0.isKeyWindow }
        ?? candidates.first { !$0.isHidden && $0.rootViewController != nil && String(describing: type(of: $0.rootViewController!)).contains("UIHostingController") }
        ?? candidates.first { !$0.isHidden }
        ?? candidates.first
}
```

##### 2.4 增强 `attemptOrientation`：宽掩码升级 + 守卫 KVC 兜底 + 修正 `revealWhenReady` 提前返回（Lines 589–620）
```swift
private func attemptOrientation(_ mask: UIInterfaceOrientationMask, in scene: UIWindowScene, round: Int, attempt: Int) {
    guard let target = window, round == orientationRound else { return }
    let wantLandscape = !mask.contains(.portrait)
    let allowed: UIInterfaceOrientationMask = wantLandscape ? .landscape : .portrait

    target.allowedOrientations = allowed
    AppDelegate.orientationLock = allowed
    refreshAllControllers(in: scene)
    target.makeKey()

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
    debug("请求\(Self.name(requestMask)) #\(attempt) lock=\(Self.name(AppDelegate.orientationLock)) 窗口=\(Self.name(target.allowedOrientations))")
    DebugLog.shared.recordOrientation("request", "attempt=\(attempt) req=\(Self.name(requestMask)) lock=\(Self.name(AppDelegate.orientationLock))")

    scene.requestGeometryUpdate(.iOS(interfaceOrientations: requestMask)) { [weak self] error in
        Task { @MainActor in
            let msg = error.localizedDescription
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
    Task { @MainActor [weak self, weak target] in
        try? await Task.sleep(nanoseconds: delay)
        guard let self, let target, self.window === target, round == self.orientationRound else { return }
        let sceneLandscape = scene.effectiveGeometry.interfaceOrientation.isLandscape
        let boundsLandscape = target.bounds.width > target.bounds.height
        self.debug("结果 #\(attempt) scene=\(scene.effectiveGeometry.interfaceOrientation.rawValue) 窗口=\(Int(target.bounds.width))×\(Int(target.bounds.height))")
        DebugLog.shared.recordOrientation("check", "attempt=\(attempt) scene=\(scene.effectiveGeometry.interfaceOrientation.rawValue) bounds=\(Int(target.bounds.width))x\(Int(target.bounds.height))")

        // 修正原 608 行边界：只有场景方向与窗口 bounds 均匹配目标方向时才算完成并结束重试
        let satisfied = wantLandscape ? (sceneLandscape && boundsLandscape) : (!sceneLandscape && !boundsLandscape)
        if satisfied {
            self.revealWhenReady()
            return
        }
        if attempt == 2 {
            self.debug("头 3 次没转成，先显示，继续重试")
            self.reveal()
        }
        if attempt + 1 < Self.maxOrientationAttempts {
            self.attemptOrientation(mask, in: scene, round: round, attempt: attempt + 1)
        } else {
            self.debug("转屏失败，保持当前方向")
            self.reveal()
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
```

##### 2.5 增强 `logOrientationQuery` 与日志去重（Lines 641–645）
记录真实窗口类名（便于确认 Gnoix 到底传了哪个 `UIWindow`），并去重写入 `DebugLog.shared.recordOrientation`：
```swift
private var lastLoggedQuery: String = ""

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
```

### Plan A 状态机回收核对

| 场景 | `AppDelegate.orientationLock` | `PlayerWindow.allowedOrientations` | 主窗状态 |
| :--- | :--- | :--- | :--- |
| 首页/浏览/网页/设置 | `.portrait` | 无窗口 | 可见（竖屏） |
| 打开视频（默认横屏） | `.landscape` | `.landscape` | 隐藏（`hiddenMain`） |
| 播放中切竖屏小窗 | `.portrait` | `.portrait` | 隐藏（关闭时淡出前恢复） |
| 竖屏小窗切回横屏 | `.landscape` | `.landscape` | 隐藏 |
| 横屏点关闭（`beginExit`） | 切黑后立即 `.portrait` | `.portrait` | 黑屏转回竖屏后 `finishExit` 才恢复 |
| 竖屏点关闭（`dismiss`） | `.portrait` | 销毁 | `willClose` 已恢复，淡出露出竖屏首页 |
| 播放中被新视频顶替 | 随新 `present` 立即设置 | 新窗口覆盖 | 不闪出，直接交接 |
| `activeScene() == nil` 异常 | 复位 `.portrait` | 无窗口 | `restoreMain()` |

---

## 三、Fallback 方案（Plan B：不回退播放器，容器下走 `fullScreenCover` + 全局 `orientationLock`）

### 什么时候需要启用 Plan B？

如果在合入 Plan A 后，Gnoix 真机诊断日志出现以下特征之一，即证明**Gnoix 容器宿主本身不允许客态新建二级 `UIWindow` 主导场景旋转**：
1. `query` 显示 `AppDelegate` 已经稳定返回 `横`（`.landscape`），但 `scene.requestGeometryUpdate` 仍持续返回系统拒绝错误，或 `scene=1` / `bounds=393×852` 连续 9 次毫无变化；
2. 隐藏主窗后宿主窗口劫持触摸或强制维持竖屏，而 v1.10.9（`fullScreenCover` 挂载在原主窗上）在同设备同 Gnoix 版本上可以正常横屏。

### 核心思路

**100% 保留 HPlayer 整套播放器（`MPVEngine` / `MPVKit`、`LocalStreamProxy`、`PlaybackController`、`PlayerVideoSurface`、`LocalPlayerView`、`PlaybackControlsView`）**，仅把外层展示容器在容器环境下从「独立新建 `PlayerWindow`」切换为「原生主窗上的 `.fullScreenCover` + 全局 `AppDelegate.orientationLock`」，复刻 v1.10.9 已在 Gnoix 验证通过的窗口模型。

> **关键发现**：经源码核查，`LocalPlayerView` 与 `PlaybackControlsView` 对 `PlayerWindow` 的耦合极低，几乎天生兼容 `fullScreenCover`：
> - `LocalPlayerView.swift:19-20, 383-387` 已内置 `if let dismissPlayerWindow { ... } else { dismiss() }`；
> - `LocalPlayerView.swift:246, 268` 在 `PlayerWindowController.shared.window == nil` 时 `needsRevealHold == false`，直接起播不阻塞；
> - `PlaybackControlsView.swift:358-360` 在 `isPresented == false` 时 `appScheme` 自动退回 `hostScheme`；
> - `PlaybackControlsView.swift:371, 448-456` 完全按 `GeometryReader` 尺寸自适应横竖屏 UI；
> - `PlaybackControlsView.swift:462` 已内嵌 `SystemVolumeHost`（含 `MPVolumeView`），不依赖 `PlayerWindow.installVolumeHUDGuard()`；
> - `PlaybackControlsView.swift:475-477` 已通过 SwiftUI 修饰符控制状态栏、`.defersSystemGestures(on: .bottom)` 与 Home Indicator；
> - `BrowserView.swift:1478, 1500` 已保留历史 sheet 收起后 250ms 延迟（原本就是为 `fullScreenCover` 设计的）。

### Plan B 具体改法（在 Plan A 基础上，仅扩展 `Sources/HPlayer/PlayerWindow.swift`）

1. **模式开关（`PlayerWindowController` 静态属性）**：
   ```swift
   /// 容器环境降级为 fullScreenCover（保留全部 HPlayer 播放内核与 UI）。
   /// 支持在 Plan A 验证若遇宿主窗口隔离时一键启用，或开放为诊断/设置开关。
   static var usesFullScreenCover: Bool {
       RuntimeEnvironment.isContainer
   }
   ```
   *(注：若担心个别 Gnoix 版本未注入 `RuntimeEnvironment` 环境变量，可追加 `|| UserDefaults.standard.bool(forKey: "player.useFullScreenCover")` 作为手动兜底开关。)*

2. **在 `View.playerWindow(item:)` / `PlayerWindowModifier` 透明分流（`Sources/HPlayer/PlayerWindow.swift:741-821`）**：
   - `BrowserView.swift:662` 的 `.playerWindow(item: $target)` 无需任何修改。
   - 当 `PlayerWindowController.usesFullScreenCover == true` 时，`playerWindow(item:)` 直接返回：
     ```swift
     self.fullScreenCover(item: item) { value in
         content(value)
             .hudHost(.player)
             // 显式置 nil，让 LocalPlayerView.closePlayer() 走标准 @Environment(\.dismiss)
             .environment(\.dismissPlayerWindow, nil)
             .onAppear {
                 PlayerWindowController.shared.enterInWindowPlayback(
                     landscape: landscape ?? PlayerWindowController.startsInLandscape
                 )
             }
             .onDisappear {
                 PlayerWindowController.shared.exitInWindowPlayback()
             }
     }
     ```
   - `playerWindow(isPresented:)` 同理在 `PlayerWindowModifier.body` 中按 `usesFullScreenCover` 分流到 `.fullScreenCover(isPresented: $isPresented)`。

3. **在 `PlayerWindowController` 增加单窗（`fullScreenCover`）方向控制分支**：
   - 新增状态 `private var inWindowSessionActive = false`。
   - **`enterInWindowPlayback(landscape: Bool)`**：
     - 置 `inWindowSessionActive = true`，重置 `log`、`presentedAt`；
     - 延迟 ~60ms 等 `fullScreenCover` 的 `UIHostingController` 挂载到主窗 VC 链后，调用 `applyInWindowOrientation(landscape ? Self.preferredLandscape() : .portrait, allowed: landscape ? .landscape : .portrait)`（内部设置 `AppDelegate.orientationLock = allowed` → `refreshAllControllers(in: scene)` → `requestOrientation(...)`，复用 Plan A 的重试与 KVC 兜底）。
   - **`setLandscape(_ landscape: Bool)`（Lines 273–279）**：
     - 在 `guard let window` 之前判断：若 `window == nil && inWindowSessionActive`，走 `applyInWindowOrientation(landscape ? Self.preferredLandscape() : .portrait, allowed: landscape ? .landscape : .portrait)`！
     - 这样 `PlaybackControlsView.swift:4142` 的 `toggleOrientation(landscape:)` **一行都不用改**，横屏按钮和竖屏按钮全部直接生效。
   - **`willClose()`（Lines 308–324）**：
     - 若 `window == nil && inWindowSessionActive`：
       - 若当前 `scene.effectiveGeometry.interfaceOrientation.isLandscape == true`，**立刻触发 `exitInWindowPlayback()`**（将 `AppDelegate.orientationLock = .portrait`、`refreshAllControllers(in: scene)`、`requestGeometryUpdate(.portrait)`），然后返回 `false`；
       - 返回 `false` 后，`PlaybackControlsView.swift:4121-4133` 会播放 300ms 淡出并在 **310ms 后** 才调 `onClose()`（即 `dismiss()`），完美复刻 v1.10.9（`6b8e289:Sources/LocalPlayerView.swift:397-402`）中「先转回竖屏再延迟 250ms dismiss 防止首页横屏错位」的时序！
   - **`exitInWindowPlayback()`**：
     - 幂等：取消挂起的转屏重试（`orientationRound += 1`），置 `inWindowSessionActive = false`，将 `AppDelegate.orientationLock = .portrait`，`refreshAllControllers(in: scene)`，若场景仍横屏则请求 `.portrait`（+ KVC 兜底）。

### Plan A vs Plan B 对比

| 维度 | Plan A（独立 `PlayerWindow` + 双保险） | Plan B（容器下 `fullScreenCover` + 全局锁） |
| :--- | :--- | :--- |
| **改动范围** | 仅 `AppDelegate.swift` + `PlayerWindow.swift` | Plan A 基础上扩展 `PlayerWindow.swift`（不动业务页/UI） |
| **HPlayer 播放器与 UI 完整度** | 100% 保留 | 100% 保留（含 mpv/中转/手势/字幕/比例/诊断） |
| **进出横屏视觉体验** | 最佳（透明窗先转完再淡入、黑屏无动画瞬切回竖屏） | 良好（打开时可能有 ~100ms 竖屏到横屏过渡；关闭靠 310ms 淡出遮挡转竖屏） |
| **对 Gnoix 二级窗口限制的免疫力** | 依赖宿主允许客态新建 `UIWindow` 参与场景旋转 | **最高**（与 v1.10.9 验证通过的窗口模型完全一致） |
| **建议执行策略** | **首选先上 Plan A**（附带全量诊断日志），若 Gnoix 一次过则最优收官 | 若 Plan A 实测日志证实宿主拦截二级 `UIWindow`，立即启用 Plan B |

---

## 四、验证清单

### 1. 本地编译与回归检查（提交补丁后执行）
- [ ] **xtool 交叉编译**：`xtool dev build -c release --ipa` 编译通过，无 Swift 6 / `@MainActor` 并发隔离告警或错误。
- [ ] **Info.plist 产物校验**：解包 `.ipa` 确认 `Info.plist` 仍包含 `UISupportedInterfaceOrientations`（3 项）、`UIBackgroundModes = [audio]`、`NSPhotoLibraryAddUsageDescription`、`UIAppFonts = [HPlayerIcons.ttf]`。
- [ ] **现有逻辑单测不回归**：运行 `bash Tests/playlist_logic/run.sh`、`bash Tests/directory_cache/run.sh`、`bash Tests/task_logic/run.sh` 全部通过。

### 2. Gnoix（iOS 18.5）真机实测矩阵
建议按顺序逐项实测，每项同时关注流畅度与日志：

1. **首次直接横屏起播（控制中心「竖屏方向锁定」开启）**
   - 从云盘目录点击任意 MP4/MKV 视频 → 应自动进入横屏全屏播放，状态栏隐藏，画面比例正常无裁切。
2. **首次直接横屏起播（控制中心「竖屏方向锁定」关闭）**
   - 手机竖持点击视频 → 自动横屏；水平旋转 180° → 能在 `landscapeLeft` / `landscapeRight` 之间自动翻转。
3. **横竖屏按钮反复切换 + 连点防抖**
   - 横屏点右下角「竖屏」按钮 → 平滑缩至顶部 16:9 小窗 + 下方影片信息/选集页；
   - 竖屏小窗点右下角「横屏」按钮 → 立即恢复全屏横屏；
   - 连续快速双击横竖屏按钮 → 不应来回弹跳或卡死在半旋转态。
4. **画面比例与手势回归**
   - 横屏切换「适应 / 填充 / 拉伸 / 16:9 / 4:3 / 2.35:1」→ 画面按比例变化且保持横屏；
   - 横屏顶边下拉控制中心一次即出，底边贴边横滑可快进快退不误触发回桌面；
   - 左右滑快进、左侧亮度、右侧音量（不弹系统自带音量条）、长按倍速均正常。
5. **横屏关闭 & 竖屏关闭回首页（防竖屏锁泄漏）**
   - 横屏状态下点左上角关闭 → 回到云盘列表且处于竖屏，此时横向翻转手机**首页必须锁定竖屏**、列表排版无横屏残留；
   - 切竖屏小窗后点关闭 → 柔和淡出回首页，首页锁定竖屏；
   - 横屏关闭后 0.2s 内立刻再次点击另一视频 → 正常进入横屏且全局动画未卡死（验证 `abandonExit` / `resumeAnimationsAfterExit`）。
6. **切集与继续观看入口**
   - 播放中通过选集列表切下一集 → 保持当前横屏状态不断流不闪回竖屏；
   - 从「继续观看」/ 播放历史 sheet 点击条目 → sheet 收起后正常弹出并横屏播放。
7. **后台切换与重返前台**
   - 横屏播放期间切到桌面再切回 Gnoix → 仍保持横屏，音量键仍不弹系统原生音量条。

### 3. 诊断日志验收判据（决定 Plan A 结案还是切 Plan B）
在播放页「更多 → 复制播放诊断信息」或设置页「日志查询」中查看本次输出：
- **Plan A 成功判据**：
  - `[播放器窗口]` 中出现 `询问 <WindowType> → 横`（不再出现 `→ 竖`）；
  - `结果 #0`（或 `#1`）即报告 `scene=3`（或 `4`）且 `窗口=宽×高`（`宽 > 高`），无连续 `系统拒绝`。
- **触发切换 Plan B 判据**：
  - `windows=...` 显示存在宿主窗口且 `询问` 全部已返回 `横`，但 `requestGeometryUpdate` 与 KVC 兜底连续 9 次均未改变 `scene`（始终 `scene=1`）或宿主报错禁止二级窗口旋转 → 启用第三节 Plan B。
