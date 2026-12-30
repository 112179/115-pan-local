# v1.11.3 在 Gnoix 容器（iOS 18.5）仍无法横屏：深度对比诊断与最小确定性修复方案

> **分析基线**：仓库 `/home/ubuntu/work/pan115-opt`，当前 `HEAD = 19455d1`（`origin/main`, `v1.11.3`），对照可横屏基线 `6b8e289`（`v1.10.9`）  
> **目标环境**：iPhone · iOS 18.5 · Gnoix 免 JIT 容器  
> **文档范围**：只读核查与工程方案（**不修改任何业务源码**）；给出直接复用 v1.10.9 `PlayerOrientation.apply`、保留 HPlayer 播放内核与 UI、且可在 Ubuntu/xtool 构建前静态验证的最小确定性修复。

---

## 一、核心结论：为什么 v1.10.9 能横屏而 v1.11.3 不能？

对 `6b8e289`（v1.10.9）与 `19455d1`（v1.11.3）逐行核查后，v1.11.3 在 Gnoix 下“点右下角旋转按钮无反应、且导出的日志只有普通 API 请求”由 **1 个高概率入口失效 + 4 个 Plan B 自身缺陷 + 1 个诊断链路失明**共同导致：

1. **【P0 最高概率 — Plan B 根本未命中】`usesFullScreenCover` 强依赖 5 个环境变量猜测，Gnoix 下若未注入则静默退回 Plan A（二级 `PlayerWindow`）**  
   - `Sources/RuntimeEnvironment.swift:10-18` 仅检测 `GNOIX_CURRENT_GUEST_APP_PATH` / `GNOIX_REAL_DOCUMENTS` / `LC_HOME_PATH` / `LC_GLOBAL_TWEAKS_FOLDER` / `LCTweakFolder`。
   - `Sources/HPlayer/PlayerWindow.swift:196-198` 定义 `usesFullScreenCover = RuntimeEnvironment.isContainer || UserDefaults.standard.bool(forKey: "player.useFullScreenCover")`，而全仓库**无任何 UI 或代码写入过 `"player.useFullScreenCover"`**。
   - 一旦当前 Gnoix 版本/经典单开模式未向客态 `getenv()` 暴露这 5 个键，`usesFullScreenCover` 静默返回 `false`，`View.playerWindow(item:)`（`PlayerWindow.swift:1114-1137`）直接走 `else` 分支创建二级 `PlayerWindow`——**100% 退回 v1.11.2 已经验证失败的 Plan A 路径**。而 v1.10.9（`6b8e289:Sources/BrowserView.swift:667`）是**无条件**使用 `.fullScreenCover(item: $target)`。

2. **【P0-B — 即使 Plan B 命中，也存在 4 处偏离 v1.10.9 的致命实现差异】**  
   - **差异 1（转场冲突 + 掩码冲突 + 私有 KVC 污染）**：v1.10.9 在 `onAppear` 只调用 `PlayerOrientation.allowAll()`（`orientationLock = .allButUpsideDown`, `force: false`，不抢在 `fullScreenCover` 模态滑入动画中转屏），用户点旋转按钮时才调用 `apply(.landscapeRight, force: true)`（`orientationLock` 与 `requestGeometryUpdate` 使用完全一致的 `.landscapeRight`，且 350ms 后二次 `refreshControllers`，绝不使用私有 KVC）。v1.11.3 的 `enterInWindowPlayback`（`PlayerWindow.swift:351-360`）在 `onAppear` 后仅 **60ms**（系统 ~350ms 模态转场中途）就强发 `requestGeometryUpdate`，同时把 `orientationLock` 锁死成 `.landscape`（排除当前 `.portrait`），并在 `attempt == 1/3` 注入 `UIDevice.current.setValue(..., forKey: "orientation")` 私有 KVC（`PlayerWindow.swift:827-831, 873-884`）、在 `attempt == 2/4/6/8` 切换宽掩码 `.landscape`、且 `error` 回调只打日志不触发即时重试（`PlayerWindow.swift:817-823`）、缺少 350ms 二次 `refreshControllers`。
   - **差异 2（`setLandscape` 的脆弱状态门控 + 静默吞点击）**：`PlayerWindowController.setLandscape(_:)`（`PlayerWindow.swift:304-326`）在 cover 模式下硬门控 `if window == nil, inWindowSessionActive`；若 `inWindowSessionActive` 为 `false`（或 `activeScene()` 异常 / 退回 Plan A 后 `window == nil`），直接落入第 317 行 `guard let window, !closing` **静默 `return` 且零日志**。v1.10.9 的 `PlayerOrientation.toggle` 无任何 session 门控。
   - **差异 3（`isSatisfied` 依赖 `mainWindow(in:)` 尺寸判断）**：`PlayerWindow.swift:844-852` 要求 `sceneLandscape && boundsLandscape`，一旦 Gnoix 存在多窗导致 `mainWindow(in:)` 选中非旋转辅助窗，会持续误判未完成并连续发 9 轮请求+KVC。v1.10.9（`6b8e289:Sources/AppDelegate.swift:201-209`）只以 `scene.effectiveGeometry.interfaceOrientation` 为准。
   - **差异 4（`isLandscapeWindow` 初始值翻转干扰）**：`PlaybackControlsView.swift:324, 450, 475-477` 将 `isLandscapeWindow` 初始化为 `PlayerWindowController.startsInLandscape`（`true`），cover 以竖屏出现时 `.onAppear` 立刻将其翻为 `false`，在 `t=0ms` 触发宿主 `UIHostingController` 的状态栏与 `.defersSystemGestures` 属性刷新，正撞 `t=60ms` 的强转窗口。

3. **【诊断盲区 — 解释为何用户日志里只有 `downurl`/`files`、零方向日志】**  
   - `DebugLog.recordOrientation(_:_:)`（`Sources/Debug/DebugLog.swift:268-277`）**只写入私有数组 `orientations`**，从未调用 `log("orientation", ...)`，也不发 `.debugLogDidChange`。
   - `LogViewerView.swift:7-11, 206-210` 仅展示 `logEntries`（日志）和 `apiRecords`（API 请求），**全仓库对 `DebugLog.shared.orientationEvents()` 的调用数为 0**。
   - 播放器自带的「复制播放诊断信息」按钮仅存在于**横屏**「更多」菜单（`PlaybackControlsView.swift:1504-1522`）与卡顿错误卡（`3253-3261`），竖屏 `portraitMoreMenu`（`2049-2080`）里根本没有入口。因此用户卡在竖屏时，在「设置 → 日志查询」里**永远只能看到 API 请求日志**。

---

## 二、五项重点逐条核查（精确到代码行与执行路径）

### 1. Plan B 是否真的在 Gnoix 下被命中？

| 检查项 | 代码位置 | 核查结果 |
| :--- | :--- | :--- |
| 环境变量检测 | `Sources/RuntimeEnvironment.swift:10-18` | 仅检查 `GNOIX_CURRENT_GUEST_APP_PATH`、`GNOIX_REAL_DOCUMENTS`、`LC_HOME_PATH`、`LC_GLOBAL_TWEAKS_FOLDER`、`LCTweakFolder`；`static let isContainer` 启动时一次性求值。 |
| `usesFullScreenCover` 开关 | `Sources/HPlayer/PlayerWindow.swift:196-198` | `RuntimeEnvironment.isContainer \|\| UserDefaults.standard.bool(forKey: "player.useFullScreenCover")`。 |
| `UserDefaults` 写入方 | 全仓库 `grep "useFullScreenCover"` | **0 处写入**，默认永远为 `false`。 |
| 分流入口 | `Sources/HPlayer/PlayerWindow.swift:1051-1075, 1114-1137` | `@ViewBuilder if PlayerWindowController.usesFullScreenCover { fullScreenCover(...) } else { PlayerWindowModifier(...) }`。 |
| 对比 v1.10.9 | `6b8e289:Sources/BrowserView.swift:667` | **无条件** `.fullScreenCover(item: $target)`，不读取 `RuntimeEnvironment.isContainer`。 |

**判定**：只要 Gnoix 当前版本/模式未注入上述 5 个环境变量之一，v1.11.3 会**静默退回 Plan A**（独立 `PlayerWindow` + `hideMain`），与 v1.11.2 失败路径完全一致；且因日志失明，无法从用户日志中分辨实际走的是 `window` 还是 `cover`。

### 2. `fullScreenCover` 宿主视图链、`AppDelegate`、`requestGeometryUpdate` 与错误回调对比

```mermaid
flowchart LR
    subgraph V1109["v1.10.9 (6b8e289, Gnoix 可横屏)"]
        A1["BrowserList\n.fullScreenCover(item:) 无条件"] --> A2["LocalPlayerView.onAppear\nPlayerOrientation.allowAll()\nlock=.allButUpsideDown, force=false"]
        A2 --> A3["用户点旋转按钮\nPlayerOrientation.toggle(currentlyLandscape:)"]
        A3 --> A4["apply(.landscapeRight, force: true)\n1. lock=.landscapeRight\n2. refreshControllers(scene)\n3. requestGeometryUpdate(.landscapeRight)\n4. 350ms 后再次 refreshControllers"]
        A4 --> A5["error 回调或 500ms isSatisfied 失败\n-> 250ms 后 retryOrientation (最多2次)\n无 KVC 污染"]
    end

    subgraph V1113["v1.11.3 (19455d1, Gnoix 锁竖屏)"]
        B1["BrowserList\n.playerWindow(item:)"] --> B2{"RuntimeEnvironment.isContainer?"}
        B2 -->|"false (极可能)"| B3["退回 Plan A: 新建 PlayerWindow + hideMain\nGnoix 宿主二级窗不参与旋转"]
        B2 -->|"true"| B4["PlayerFullScreenCoverContent.onAppear\n60ms 后 (模态动画中途!) 强发转横屏"]
        B4 --> B5["attemptOrientation\n1. lock=.landscape (不含竖屏)\n2. 60ms 发 .landscapeRight\n3. error 回调只打日志不重试\n4. attempt=1/3 调私有 KVC\n5. attempt=2/4/6/8 改宽掩码 .landscape\n6. 漏 350ms 二次 refreshControllers\n7. satisfied 检查 mainWindow.bounds"]
    end
```

逐点源码对照：

| 维度 | v1.10.9 (`6b8e289`) | v1.11.3 (`19455d1` Plan B) | 影响分析 |
| :--- | :--- | :--- | :--- |
| **宿主视图链** | `TabView -> NavigationStack -> BrowserList -> .fullScreenCover -> LocalPlayerView` (`BrowserView.swift:667`) | 同链路，外包 `PlayerFullScreenCoverContent` + `.hudHost(.player)` (`PlayerWindow.swift:1015-1038`) | 视图链本身兼容，问题不在 SwiftUI 嵌套层数。 |
| **`AppDelegate` 代理** | 无分支直接 `return AppDelegate.orientationLock` (`6b8e289:Sources/AppDelegate.swift:8-11`) | 分支判断 `PlayerWindow` / `window ?? exitingWindow` / `orientationLock` + 写日志 (`Sources/AppDelegate.swift:9-22`) | Cover 模式下虽落入 `else` 返回 `orientationLock`，但不如 v1.10.9 零分支纯函数干净；退回 Plan A 时则与 `PlayerWindow` 耦合。 |
| **进入播放页策略** | `onAppear` 调用 `PlayerOrientation.allowAll()` (`force: false`) (`6b8e289:Sources/LocalPlayerView.swift:257`) | `onAppear` 后 **60ms** 在 `fullScreenCover` 滑入动画中途强发 `requestGeometryUpdate` (`PlayerWindow.swift:351-360`) | iOS 18.5 模态转场（~350ms）进行中调用 `requestGeometryUpdate` 极易被拒绝或吞掉。 |
| **`orientationLock` vs `requestMask`** | 两者严格一致：`.landscapeRight` ↔ `.landscapeRight`，`.portrait` ↔ `.portrait` (`6b8e289:Sources/AppDelegate.swift:74,112,145`) | `orientationLock = .landscape`，但 `requestMask` 在 `.landscapeRight` 与 `.landscape` 间交替 (`PlayerWindow.swift:794-812`) | 进入即锁死 `.landscape`（排除当前 `.portrait`），且宽掩码 `.landscape` 缺少明确侧向。 |
| **错误回调与重试** | `error != nil` 立即触发 `retryOrientation`（250ms 后重刷 VC 再发），与 500ms 核对用 `retriedAttempt` 去重，最多 2 次 (`6b8e289:Sources/AppDelegate.swift:145-198`) | `error` 回调**仅打日志不重试** (`PlayerWindow.swift:817-823`)；固定 450/800ms 盲试 9 次（~6.5s） | 首轮失败后浪费等待，且连续 9 次重试延长异常状态。 |
| **350ms 二次 VC 刷新** | 有：`apply` 末尾 350ms 后再调 `refreshControllers(in: scene)` (`6b8e289:Sources/AppDelegate.swift:131-135`) | **缺失** | iOS 旋转重建布局后 VC 方向缓存未补刷。 |
| **私有 KVC 兜底** | **无** | `attempt == 1 \|\| 3` 调 `UIDevice.current.setValue(..., forKey: "orientation")` + `attemptRotationToDeviceOrientation()` (`PlayerWindow.swift:827-831, 873-884`) | iOS 16–18.5 已废弃，Gnoix hook 环境下可能污染 `UIDevice.current.orientation` 状态机。 |
| **成功判定 `isSatisfied`** | 仅检查 `scene.effectiveGeometry.interfaceOrientation` (`6b8e289:Sources/AppDelegate.swift:201-209`) | 要求 `sceneLandscape && boundsLandscape`（依赖 `mainWindow(in:)`）(`PlayerWindow.swift:844-852`) | 容器多窗选错 `refWindow` 时持续误判未完成。 |

### 3. `PlaybackControlsView.toggleOrientation` → `PlayerWindowController.setLandscape(true)` 链路核查

- **按钮点击路径**：
  - 竖屏小窗右下角按钮：`Sources/HPlayer/PlaybackControlsView.swift:2022` `Button { toggleOrientation(landscape: false) }`（`inlineControls` 的 `.zIndex(2)` 在 `PlaybackGestureSurface` 之上，不被手势拦截）。
  - 横屏底栏右下角按钮：`Sources/HPlayer/PlaybackControlsView.swift:815` `Button { toggleOrientation(landscape: landscape) }`。
  - 统一入口：`PlaybackControlsView.swift:4142-4145` 调用 `PlayerWindowController.shared.setLandscape(!landscape)`。
- **拦截/防抖风险点（`Sources/HPlayer/PlayerWindow.swift:304-326`）**：
  1. **防抖静默丢弃**：`now.timeIntervalSince(lastManualToggleAt) > 0.35`（Line 308/319），命中时直接 `return` 无日志（对比 v1.10.9 `6b8e289:Sources/AppDelegate.swift:65-69` 0.45s 防抖但会明确记录 `debounced`）。
  2. **脆弱门控静默丢弃**：Line 305 `if window == nil, inWindowSessionActive` + Line 317 `guard let window, !closing, let scene = window.windowScene else { return }`。一旦 `inWindowSessionActive == false` 且 `window == nil`（例如 cover 重建触发旧 `onDisappear`，或 Plan A 建窗失败），**点击右下角按钮会被静默吞掉、零动作、零日志**。
  3. **极性确认**：竖屏点击传入 `landscape = false` → `!landscape = true` → `setLandscape(true)`，极性本身正确；但一旦底层转屏失败，页面保持竖屏（`full.size.width < full.size.height`），下次点击仍不断传 `setLandscape(true)`，而 `AppDelegate.orientationLock` 已被卡在 `.landscape`。

### 4. `willClose` / `exitInWindowPlayback` 是否过早锁回 `.portrait`？

- 全仓 `grep` 核实所有调用点：
  - `willClose()` 仅在 `PlaybackControlsView.swift:4113`（`closePlayer()` 用户主动点击关闭按钮时）被调用，播放与旋转期间**不会被误调**。
  - `exitInWindowPlayback()` 仅在 `PlayerWindow.swift:474`（`willClose`）与 `PlayerWindow.swift:1035`（`PlayerFullScreenCoverContent.onDisappear`）被调用。
- **结论**：正常单集播放期间 `willClose` 不会过早锁回 `.portrait`。但将 `inWindowSessionActive` 状态机绑定在 `PlayerFullScreenCoverContent` 的 `onAppear`/`onDisappear` 上本身是多余的脆弱层；直接沿用 v1.10.9 在 `LocalPlayerView` / cover 生命周期内无状态调用 `PlayerOrientation.allowAll()` 与 `PlayerOrientation.apply(.portrait, force: PlayerOrientation.isLandscape)` 更可靠。

### 5. `UISupportedInterfaceOrientations`、`Info-xtool.plist` 与 SwiftUI 修饰符核查

- **`Support/Info-xtool.plist:29-34`** 与 **`project.yml:56-59`**：均完整声明 `UIInterfaceOrientationPortrait`、`UIInterfaceOrientationLandscapeLeft`、`UIInterfaceOrientationLandscapeRight`，与 v1.10.9（`6b8e289:Support/Info-xtool.plist:19-24`）完全一致。新增的 `UIAppFonts`、`NSPhotoLibraryAddUsageDescription`、`UIBackgroundModes(audio)` 不影响方向仲裁。
- **`Sources/App.swift:32`**：`.statusBarHidden(false)` 与 v1.10.9 完全一致。
- **`Sources/HPlayer/PlaybackControlsView.swift:324, 450, 475-477`**：
  - `.statusBarHidden(isLandscapeWindow)`、`.defersSystemGestures(on: isLandscapeWindow ? .bottom : [])`、`.persistentSystemOverlays(controlsVisible ? .automatic : .hidden)` **本身不会阻止旋转**。
  - 但 `isLandscapeWindow` 初始值为 `PlayerWindowController.startsInLandscape`（`true`），在 cover 模式下打开瞬间为竖屏，`.onAppear { isLandscapeWindow = landscape }` 立刻将其翻为 `false`，触发多余的状态栏/手势边缘更新；建议在 `usesFullScreenCover` 模式下将其初始值设为 `false`（以真实 `GeometryReader` 尺寸为准）。

---

## 三、最小、确定性修复方案（直接复用 v1.10.9 `PlayerOrientation.apply`）

### 设计原则
1. **彻底摆脱 `RuntimeEnvironment.isContainer` 猜测**：播放器展示层**无条件默认使用 `fullScreenCover` + v1.10.9 `PlayerOrientation`**（与 v1.10.9 行为完全一致，不因任何 Gnoix 版本缺失环境变量而退回二级 `PlayerWindow`；如未来原生 iOS 需要实验独立窗口，仅保留显式 opt-in 开关 `UserDefaults["player.useSeparateWindow"]`，默认 `false`）。
2. **100% 保留 HPlayer 播放器 UI 与内核**：`MPVEngine`、`PlaybackController`、`LocalStreamProxy`、`PlayerVideoSurface`、`LocalPlayerView`、`PlaybackControlsView` 的播放内核、手势、字幕、选集、画质/比例、样式均保持不变。
3. **100% 复刻 v1.10.9 已验证的方向驱动**：恢复 `6b8e289:Sources/AppDelegate.swift` 的无分支 `supportedInterfaceOrientationsFor` 与 `enum PlayerOrientation`（`.allButUpsideDown` 进场解锁 + 精确 mask 强转 + `error` 即时重试 + 500ms `isSatisfied` 核对 + 350ms 二次 `refreshControllers` + 零私有 KVC）。
4. **打通 Gnoix 现场诊断**：让 `DebugLog.recordOrientation` 同步写入 `DebugLog.log("orientation", ...)`，使所有方向事件立即可在「设置 → 日志查询」中查看与复制。

### 修改文件与函数清单（共 3 个核心文件 + 1 处可选 1 行优化）

---

#### 文件 1：`Sources/AppDelegate.swift`（恢复 v1.10.9 方向代理与 `PlayerOrientation`）

- **修改函数**：
  1. `AppDelegate.application(_:supportedInterfaceOrientationsFor:)`：恢复为无分支直接返回 `AppDelegate.orientationLock`（完全对齐 `6b8e289:Sources/AppDelegate.swift:8-11`）。
  2. 恢复 `@MainActor enum PlayerOrientation`（完整复用 `6b8e289:Sources/AppDelegate.swift:35-242`），并新增一个极简 `setLandscape(_ landscape: Bool)`（复用相同 0.45s 防抖与 `apply(_:force:)`，消除双层取反歧义）。

**关键代码**：
```swift
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        AppDelegate.orientationLock
    }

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

@MainActor
enum PlayerOrientation {
    private static var lastToggleAt = Date.distantPast
    private static var generation = 0
    private static var retriedAttempt = -1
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

    static func toggle(currentlyLandscape: Bool? = nil) {
        guard let scene = currentScene() else {
            DebugLog.shared.recordOrientation("toggle", "no scene → ignored")
            return
        }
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
        // 完全沿用 6b8e289:Sources/AppDelegate.swift:111-136：
        // 1. AppDelegate.orientationLock = mask
        // 2. generation += 1, retriedAttempt = -1, retryTask?.cancel()
        // 3. refreshControllers(in: scene)
        // 4. guard force else { return } -> requestOrientation(mask, token: token, attempt: 0)
        // 5. 350ms 后若 token == generation 再次 refreshControllers(in: scene)
    }

    // requestOrientation / retryOrientation / isSatisfied / interfaceOrientation /
    // refreshControllers / currentScene / maskName 原样复用 6b8e289:Sources/AppDelegate.swift:139-242
}
```

---

#### 文件 2：`Sources/HPlayer/PlayerWindow.swift`（无条件启用 `fullScreenCover` + 桥接 `PlayerOrientation`）

- **修改函数 / 属性（仅 5 处）**：
  1. `PlayerWindowController.usesFullScreenCover`（Lines 196-198）：
     - 改为**默认无条件 `true`**（彻底移除 `RuntimeEnvironment.isContainer` 依赖）：
       ```swift
       /// 统一采用 v1.10.9 验证通过的 fullScreenCover + PlayerOrientation 动态方向锁，
       /// 不依赖 RuntimeEnvironment 环境变量猜测（仅保留隐藏 opt-in 键供排查对照）。
       nonisolated static var usesFullScreenCover: Bool {
           !UserDefaults.standard.bool(forKey: "player.useSeparateWindow")
       }
       ```
  2. `PlayerWindowController.setLandscape(_ landscape: Bool)`（Lines 304-326）：
     - **移除 `inWindowSessionActive` 门控**，cover 模式（`window == nil`）无条件直连 `PlayerOrientation.setLandscape(landscape)`：
       ```swift
       func setLandscape(_ landscape: Bool) {
           if window == nil {
               PlayerOrientation.setLandscape(landscape)
               return
           }
           // （以下仅独立窗口 opt-in 分支保留）
           ...
       }
       ```
  3. `PlayerWindowController.enterInWindowPlayback(landscape: Bool)`（Lines 333-361）：
     - 记录环境诊断面包屑（一眼确认模式与 `isContainer` 真实值）；
     - 立即执行 `PlayerOrientation.allowAll()`（与 v1.10.9 `LocalPlayerView.swift:257` 一致：解锁 `.allButUpsideDown`，物理横放即生效，且绝不干扰 `fullScreenCover` 模态滑入动画）；
     - 不在 60ms 强转、不调用私有 KVC；仅按需调用 `PlayerOrientation.matchDevice()`（若手机此时已横持则自动对齐横屏）：
       ```swift
       func enterInWindowPlayback(landscape: Bool) {
           abandonExit()
           inWindowSessionActive = true
           inWindowSessionID += 1
           let sceneOri = activeScene()?.effectiveGeometry.interfaceOrientation.rawValue ?? -1
           DebugLog.shared.recordOrientation(
               "enter",
               "mode=fullScreenCover isContainer=\(RuntimeEnvironment.isContainer) wantLandscape=\(landscape) scene=\(sceneOri)"
           )
           // 复刻 v1.10.9 LocalPlayerView.onAppear：先放开全方向，避免在 fullScreenCover 模态转场中途强发几何更新
           PlayerOrientation.allowAll()
           PlayerOrientation.matchDevice()
       }
       ```
       > **关于「打开即自动横屏」的确定性权衡**：
       > - **首选（最确定，100% 复刻 v1.10.9）**：如上 `allowAll()` + `matchDevice()`，竖持打开显示 HPlayer 竖屏小窗页，横持或点右下角旋转按钮立刻切横屏，零模态转场竞争。
       > - **若产品要求竖持打开也自动横屏**：在 `enterInWindowPlayback` 末尾追加**等待 450ms（等 `fullScreenCover` 350ms 动画完全结束）**再检查 `guard inWindowSessionActive, inWindowSessionID == session, landscape, !PlayerOrientation.isLandscape` 后调用 `PlayerOrientation.apply(.landscapeRight, force: true)`；但注意必须保留 `t=0ms` 的 `allowAll()` 与 **≥450ms 延迟**，不可退回 60ms！
  4. `PlayerWindowController.willClose()`（Lines 470-478）：
     - Cover 模式（`window == nil`）直接调用 `exitInWindowPlayback()` 并返回 `false`（让 `PlaybackControlsView.closePlayer()` 的 310ms 淡出遮挡转回竖屏，完全复刻 v1.10.9 `LocalPlayerView.swift:397-403` 的 250ms 延迟 `dismiss()`）。
  5. `PlayerWindowController.exitInWindowPlayback()`（Lines 376-430）：
     - 精简为直接委托 `PlayerOrientation`（删除 KVC 兜底和手写 350ms timer）：
       ```swift
       func exitInWindowPlayback() {
           inWindowSessionActive = false
           inWindowSessionID += 1
           guard window == nil, exitingWindow == nil else { return }
           let needForce = PlayerOrientation.isLandscape
           DebugLog.shared.recordOrientation("exit", "forcePortrait=\(needForce)")
           PlayerOrientation.apply(.portrait, force: needForce)
       }
       ```

---

#### 文件 3：`Sources/Debug/DebugLog.swift`（打通日志查询页可见性）

- **修改函数**：`DebugLog.recordOrientation(_:_:)`（Lines 268-277）
- **改法（+2 行）**：在写入 `orientations` 后同步镜像到 `log("orientation", "[\(action)] \(detail)")`：
  ```swift
  func recordOrientation(_ action: String, _ detail: String) {
      let truncated = Self.truncate(detail, to: Self.maxOrientationDetailChars)
      let event = DebugOrientationEvent(time: Date().timeIntervalSince1970,
                                        action: action,
                                        detail: truncated)
      lock.lock()
      orientations.append(event)
      if orientations.count > Self.maxOrientations {
          orientations.removeFirst(orientations.count - Self.maxOrientations)
      }
      lock.unlock()
      // 同步写入通用诊断日志，使「设置 → 日志查询」直接可见并可一键复制/分享
      log("orientation", "[\(action)] \(truncated)")
  }
  ```
- **效果**：无需改动 `LogViewerView.swift`，用户打开「设置 → 日志查询 → 日志」并搜索 `orientation` 即可看到完整方向时间线。

---

#### 文件 4（可选 1 行优化）：`Sources/HPlayer/PlaybackControlsView.swift`

- **修改点**：Line 324
  ```swift
  @State private var isLandscapeWindow = !PlayerWindowController.usesFullScreenCover && PlayerWindowController.startsInLandscape
  ```
- **作用**：`fullScreenCover` 竖屏进入时，`isLandscapeWindow` 初始即为 `false`，消除 `.onAppear` 时 `true → false` 的无效状态栏与 `.defersSystemGestures` 重绘抖动。

---

## 四、xtool / Ubuntu 构建前静态调试检查与单元测试脚本

以下步骤全部可在当前 Ubuntu 宿主机（无需 Xcode / 真机）于 `xtool dev build` 之前执行，确保代码路径、符号与状态机逻辑 100% 符合预期。

### 1. 静态 grep / 配置 / 控制流断言脚本（`bash` + `python3`）

在仓库根目录执行（任一断言失败即返回非零退出码）：

```bash
#!/usr/bin/env bash
set -euo pipefail
cd /home/ubuntu/work/pan115-opt

echo "== [1/5] Info-xtool.plist & xtool.yml 方向配置校验 =="
python3 - <<'PY'
import plistlib, pathlib
xtool_yml = pathlib.Path("xtool.yml").read_text()
assert "infoPath: Support/Info-xtool.plist" in xtool_yml, "xtool.yml 未指向 Support/Info-xtool.plist"
plist = plistlib.loads(pathlib.Path("Support/Info-xtool.plist").read_bytes())
orientations = set(plist.get("UISupportedInterfaceOrientations", []))
required = {
    "UIInterfaceOrientationPortrait",
    "UIInterfaceOrientationLandscapeLeft",
    "UIInterfaceOrientationLandscapeRight",
}
missing = required - orientations
assert not missing, f"Info-xtool.plist 缺少方向声明: {missing}"
print("OK: Info-xtool.plist UISupportedInterfaceOrientations =", sorted(orientations))
PY

echo "== [2/5] AppDelegate & PlayerOrientation 符号与无分支代理断言 =="
grep -q "static var orientationLock: UIInterfaceOrientationMask = .portrait" Sources/AppDelegate.swift
grep -q "enum PlayerOrientation" Sources/AppDelegate.swift
grep -q "static func allowAll()" Sources/AppDelegate.swift
grep -q "static func toggle(" Sources/AppDelegate.swift
grep -q "static func apply(" Sources/AppDelegate.swift
grep -q "requestGeometryUpdate" Sources/AppDelegate.swift
grep -q "refreshControllers(in" Sources/AppDelegate.swift
# 断言 AppDelegate 不再写死 static let orientationLock
! grep -q "static let orientationLock" Sources/AppDelegate.swift

echo "== [3/5] PlayerWindow 控制流断言（无环境变量猜测 / 无 session 吞点击 / 无 KVC） =="
python3 - <<'PY'
import pathlib, re
src = pathlib.Path("Sources/HPlayer/PlayerWindow.swift").read_text()

# 3a. usesFullScreenCover 不得依赖 RuntimeEnvironment.isContainer
m = re.search(r"static var usesFullScreenCover: Bool \{([^}]*)\}", src, re.S)
assert m, "未找到 usesFullScreenCover"
assert "RuntimeEnvironment.isContainer" not in m.group(1), \
    f"usesFullScreenCover 仍依赖 RuntimeEnvironment.isContainer: {m.group(1)}"

# 3b. setLandscape 的 cover 分支不得受 inWindowSessionActive 门控，且必须调用 PlayerOrientation
m = re.search(r"func setLandscape\(_ landscape: Bool\) \{(.+?)\n    \}", src, re.S)
assert m, "未找到 setLandscape"
body = m.group(1)
assert "if window == nil, inWindowSessionActive" not in body, "setLandscape 仍含脆弱 inWindowSessionActive 门控"
assert "PlayerOrientation." in body, "setLandscape 未委托给 PlayerOrientation"

# 3c. enterInWindowPlayback / exitInWindowPlayback 必须调用 PlayerOrientation，且不含私有 KVC
for fn in ["enterInWindowPlayback", "exitInWindowPlayback"]:
    fm = re.search(rf"func {fn}\([^{{]*\)\s*\{{(.+?)\n    \}}", src, re.S)
    assert fm, f"未找到 {fn}"
    assert "PlayerOrientation." in fm.group(1), f"{fn} 未调用 PlayerOrientation"
    assert 'forKey: "orientation"' not in fm.group(1), f"{fn} 仍包含私有 KVC"
    assert "attemptLegacyOrientationFallback" not in fm.group(1), f"{fn} 仍调用 KVC 兜底"

print("OK: PlayerWindow.swift 控制流与去 KVC 断言全部通过")
PY

echo "== [4/5] PlaybackControlsView 按钮连线与 DebugLog 可见性断言 =="
grep -q "PlayerWindowController.shared.setLandscape(!landscape)" Sources/HPlayer/PlaybackControlsView.swift
grep -q "PlayerWindowController.shared.willClose()" Sources/HPlayer/PlaybackControlsView.swift
python3 - <<'PY'
import pathlib, re
src = pathlib.Path("Sources/Debug/DebugLog.swift").read_text()
m = re.search(r"func recordOrientation\([^{]*\)\s*\{(.+?)\n    \}", src, re.S)
assert m, "未找到 recordOrientation"
assert 'log("orientation"' in m.group(1), "recordOrientation 未镜像到 DebugLog.log，LogViewerView 将看不到方向日志！"
print("OK: DebugLog.recordOrientation 已镜像到通用日志")
PY

echo "== [5/5] 业务入口未丢失 .playerWindow(item:) 绑定 =="
grep -q '\.playerWindow(item: \$target)' Sources/BrowserView.swift
echo "ALL STATIC CHECKS PASSED"
```

### 2. Ubuntu 本地 Swift 逻辑单元测试脚本（使用 `~/swift/usr/bin/swiftc` 直接编译运行）

本机已具备 `/home/ubuntu/swift/usr/bin/swiftc`，无需 UIKit 即可做两项真实编译运行测试：
1. **真实编译 `Sources/Debug/DebugLog.swift`**（配合 1 行 `LogViewerView` stub），断言 `recordOrientation` 写入后，`DebugLog.shared.logEntries(category: "orientation")` 能直接读出对应日志。
2. **验证 `PlayerOrientation` 状态机核心不变量**：
   - `allowAll()` 设置 `orientationLock == .allButUpsideDown` 且不发 `requestGeometryUpdate`；
   - `setLandscape(true)`（竖屏点右下角按钮）→ `target == .landscapeRight`、`orientationLock == .landscapeRight`、先 `refreshControllers` 再 `requestGeometryUpdate`；
   - `setLandscape(false)`（横屏点右下角按钮）→ `target == .portrait`；
   - 0.45s 内连点防抖：第二次被忽略且记录 `debounced`；
   - 错误回调 + 500ms 核对双重触发只重试 1 次（`retriedAttempt` 去重），最多重试 2 次；
   - 退场 `apply(.portrait, force: true)` 递增 `generation`，自动作废挂起的旧横屏重试。

可执行脚本示例（放在临时目录 `/tmp/test_orientation` 执行，不污染仓库）：

```bash
#!/usr/bin/env bash
set -euo pipefail
SWIFTC="${HOME}/swift/usr/bin/swiftc"
TMP="/tmp/pan115-orientation-test"
rm -rf "$TMP" && mkdir -p "$TMP"

cat > "$TMP/test_main.swift" <<'SWIFT'
import Foundation

// 1. 供 Sources/Debug/DebugLog.swift 编译所需的最小 stub
enum LogViewerView {
    nonisolated(unsafe) static var isOpen = false
}

// 2. 复刻 PlayerOrientation 状态机纯逻辑（与 UIKit 解耦，验证极性/防抖/代号/重试去重）
struct Mask: OptionSet, Equatable {
    let rawValue: Int
    static let portrait = Mask(rawValue: 1 << 0)
    static let landscapeLeft = Mask(rawValue: 1 << 1)
    static let landscapeRight = Mask(rawValue: 1 << 2)
    static let landscape: Mask = [.landscapeLeft, .landscapeRight]
    static let allButUpsideDown: Mask = [.portrait, .landscapeLeft, .landscapeRight]
}

final class MockOrientationEngine {
    var orientationLock: Mask = .portrait
    var sceneOrientation: Mask = .portrait
    var lastToggleAt: TimeInterval = -100
    var generation = 0
    var retriedAttempt = -1
    var requests: [(Mask, Int, Int)] = []
    var refreshCount = 0

    func allowAll() { apply(.allButUpsideDown, force: false) }

    func setLandscape(_ landscape: Bool, now: TimeInterval) -> Bool {
        toggle(currentlyLandscape: !landscape, now: now)
    }

    @discardableResult
    func toggle(currentlyLandscape: Bool?, now: TimeInterval) -> Bool {
        guard now - lastToggleAt > 0.45 else { return false }
        lastToggleAt = now
        let isLand = currentlyLandscape ?? (sceneOrientation != .portrait)
        let target: Mask = isLand ? .portrait : .landscapeRight
        apply(target, force: true)
        return true
    }

    func apply(_ mask: Mask, force: Bool) {
        orientationLock = mask
        generation += 1
        let token = generation
        retriedAttempt = -1
        refreshCount += 1
        guard force else { return }
        requests.append((mask, token, 0))
    }

    func isSatisfied(_ mask: Mask) -> Bool {
        if sceneOrientation == .landscapeLeft || sceneOrientation == .landscapeRight {
            return !mask.intersection(.landscape).isEmpty
        }
        return mask.contains(.portrait)
    }

    func tryRetry(_ mask: Mask, token: Int, attempt: Int) -> Bool {
        guard token == generation else { return false }
        guard retriedAttempt != attempt else { return false }
        retriedAttempt = attempt
        guard attempt < 2 else { return false }
        orientationLock = mask
        refreshCount += 1
        requests.append((mask, token, attempt + 1))
        return true
    }
}

func check(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

// --- 测试 A：DebugLog.recordOrientation 镜像到通用日志 ---
DebugLog.shared.recordOrientation("enter", "mode=fullScreenCover isContainer=false scene=1")
let entries = DebugLog.shared.logEntries(limit: 20, category: "orientation")
check(!entries.isEmpty, "DebugLog.recordOrientation 未写入 category=orientation 的通用日志")
check(entries.last!.message.contains("[enter] mode=fullScreenCover"), "日志内容不匹配: \(entries.last!.message)")

// --- 测试 B：PlayerOrientation 状态机不变量 ---
let eng = MockOrientationEngine()
eng.allowAll()
check(eng.orientationLock == .allButUpsideDown, "allowAll 未解锁全方向")
check(eng.requests.isEmpty, "allowAll 不应主动发 requestGeometryUpdate")

// 竖屏点右下角按钮 -> setLandscape(true) -> landscapeRight
check(eng.setLandscape(true, now: 1.0) == true, "首次点击应通过")
check(eng.orientationLock == .landscapeRight, "点横屏后 orientationLock 应为 .landscapeRight")
check(eng.requests.last?.0 == .landscapeRight, "请求 mask 应为 .landscapeRight")
let landToken = eng.generation

// 0.2s 后连点防抖
check(eng.setLandscape(true, now: 1.2) == false, "0.45s 内连点必须防抖拦截")

// 错误回调 + 500ms 核对去重，最多 2 次重试
check(eng.tryRetry(.landscapeRight, token: landToken, attempt: 0) == true, "attempt 0 首次重试应放行")
check(eng.tryRetry(.landscapeRight, token: landToken, attempt: 0) == false, "attempt 0 重复重试必须去重")
check(eng.tryRetry(.landscapeRight, token: landToken, attempt: 1) == true, "attempt 1 重试应放行")
check(eng.tryRetry(.landscapeRight, token: landToken, attempt: 2) == false, "超过 2 次重试必须停止")

// 旋转成功后 isSatisfied 为 true
eng.sceneOrientation = .landscapeRight
check(eng.isSatisfied(.landscapeRight), "横屏后 isSatisfied 应为 true")

// 退场切竖屏使旧 token 全部作废
eng.apply(.portrait, force: true)
check(eng.orientationLock == .portrait, "退场后必须锁回 .portrait")
check(eng.tryRetry(.landscapeRight, token: landToken, attempt: 0) == false, "旧 token 必须被 generation 作废")

print("ALL ORIENTATION UNIT TESTS PASSED")
SWIFT

"$SWIFTC" -swift-version 5 -Onone -o "$TMP/orientation_tests" \
  "$TMP/test_main.swift" \
  /home/ubuntu/work/pan115-opt/Sources/Debug/DebugLog.swift
"$TMP/orientation_tests"
```

### 3. `xtool dev build` 构建后 `.ipa` 产物静态复核

```bash
# 1) 校验打包进 IPA 的 Info.plist 方向键未丢失
unzip -p xtool/Pan115Local.ipa Payload/Pan115Local.app/Info.plist | python3 -c '
import plistlib, sys
p = plistlib.load(sys.stdin.buffer)
print("Version:", p.get("CFBundleShortVersionString"), "Build:", p.get("CFBundleVersion"))
print("Orientations:", p.get("UISupportedInterfaceOrientations"))
assert set(p.get("UISupportedInterfaceOrientations", [])) >= {
    "UIInterfaceOrientationPortrait",
    "UIInterfaceOrientationLandscapeLeft",
    "UIInterfaceOrientationLandscapeRight",
}
'

# 2) 校验二进制内已编入 PlayerOrientation 与 orientation 日志标签
unzip -p xtool/Pan115Local.ipa Payload/Pan115Local.app/Pan115Local | \
  strings | grep -E "PlayerOrientation|mode=fullScreenCover|currentlyLandscape=" | head -n 20
```

---

## 五、Gnoix（iOS 18.5）真机该看哪条日志与判读指南

### 1. 日志查看路径（竖屏卡死也能直接看）
1. 进入播放器，尝试点击右下角旋转按钮（并试着物理横持手机一次），再关闭播放页；
2. 打开 App 底部 **「设置」→「日志查询」**；
3. 保持顶部为 **「日志」** 标签（**不是**「API 请求」标签），在搜索框输入 **`orientation`**；
4. 点右上角复制/分享按钮导出全部匹配行。

### 2. 正常横屏的预期日志序列（逐行对照）

| 顺序 | 预期日志片段 | 含义 |
| :--- | :--- | :--- |
| 1 | `[orientation] [enter] mode=fullScreenCover isContainer=... scene=1` | 确认 **100% 进入 `fullScreenCover` 模式**；同时直接暴露 `RuntimeEnvironment.isContainer` 在当前 Gnoix 的真实值（`true` 或 `false`）。 |
| 2 | `[orientation] [apply] target=allButUpsideDown force=false` | 进场解锁全方向，不抢模态转场。 |
| 3 | `[orientation] [toggle] currentlyLandscape=false → target=landscapeRight` | 右下角旋转按钮确实命中，无静默丢弃、无防抖误拦。 |
| 4 | `[orientation] [apply] target=landscapeRight force=true` | 全局 `AppDelegate.orientationLock` 置为 `.landscapeRight` 并刷新全场景 VC。 |
| 5 | `[orientation] [request] target=landscapeRight attempt=0 token=...` | 发出 `scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))`。 |
| 6 | `[orientation] [check] target=landscapeRight attempt=0 satisfied` | 500ms 核对 `scene.effectiveGeometry.interfaceOrientation` 已落入横屏，旋转完成。 |
| 7 | `[orientation] [exit] forcePortrait=true` → `[apply] target=portrait force=true` | 关闭播放页时锁回竖屏并等待 310ms 淡出后 `dismiss()`，防止首页横屏错位。 |

### 3. 异常分支快速判读表（若仍无法横屏，按日志一锤定音）

| 在「日志查询 (`orientation`)」中看到的现象 | 根因定位 | 下一步动作 |
| :--- | :--- | :--- |
| **完全搜不到 `orientation` 分类** | 仍运行旧包，或 `DebugLog.recordOrientation` 未镜像到 `log()` | 核对「设置」页版本号/构建号；确认 IPA 重新安装覆盖。 |
| **`[enter]` 显示 `isContainer=false`** | **证实 P0 根因**：你的 Gnoix 确实未注入 5 个环境变量，v1.11.3 此前一直在走 Plan A | 本修复已移除 `isContainer` 门控，观察后续 `[toggle]`/`[check]` 是否立刻变 `satisfied`。 |
| **点了按钮没有任何 `[toggle]` 日志** | 点击被拦截或按钮回调未触发 | 检查播放页是否处于锁屏态（`locked == true`）或控制栏已自动隐藏。 |
| **`[toggle] debounced (last ...ms ago)`** | 0.45s 防抖触发 | 正常现象，间隔 >0.5s 单击一次。 |
| **`[request]` 后紧跟 `[error] ...` 且 `attempt=0,1,2` 全报错** | Gnoix 容器或 iOS 18.5 显式拒绝 `requestGeometryUpdate` | 记录具体 `NSError` 域与文案；同时测试**关闭控制中心竖屏锁后物理横放手机**，判断是仅拒绝主动 `requestGeometryUpdate` 还是整个宿主拦截了 `supportedInterfaceOrientationsFor`。 |
| **无 `[error]`，但 `[check] ... not satisfied → retry` 连续到 `giving up (max 2 retries)`** | 宿主静默吞掉 `requestGeometryUpdate` 或未把 `AppDelegate` 注册为容器代理 | 对比同设备 v1.10.9 IPA 的 `Info.plist`（尤其 `UISupportedInterfaceOrientations` 与 `UIBackgroundModes`）以及 Gnoix 对该 App 的单开/多开容器模式设置。 |
