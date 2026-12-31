# 移植 HPlayer 播放器无法全屏：根因诊断与最小安全修复方案

> **分析基线**：`/home/ubuntu/work/pan115-opt`，当前 `HEAD = 28620ba`（`v1.11.6`），对照可全屏基线 `6b8e289`（`v1.10.9`，AetherEngine）与失败回滚基线 `9ffc7f8`（`v1.11.5`）  
> **目标环境**：iPhone · iOS 18.5 · 原生安装 / Gnoix 经典单开 / Gnoix 多任务浮窗（`UISceneErrorDomain Code=101`）  
> **构建约束**：Ubuntu `xtool dev build`（`iPhoneOS27.1.sdk` 交叉编译后补丁至 `sdk=26.2` 运行在 iOS 18.5）——**严禁引入任何非弱（`weak=0`）`SwiftUICore` / 新 SDK 符号，严禁导致 `__swift5_typeref` 膨胀**  
> **文档范围**：只写方案文档，不修改任何业务源码。

---

## 一、精确根因：为什么「原来移植过来的项目就无法全屏」？

### 1.1 一句话结论

用户指出「是原来移植过来的项目就无法全屏」**完全切中要害**——问题不是单一的 `Code=101`，而是 **3 层叠加故障**：

1. **【架构主因 — HPlayer 原项目无独立全屏态】**：原版 HPlayer 将「是否全屏」**100% 硬绑定为窗口真实宽高比 `full.size.width > full.size.height`**，没有独立 `isFullscreen` 状态；竖屏时页面被拆为「顶部 16:9 小窗 + 下方信息页」，点击右下角全屏按钮**唯一的动作就是调用系统转屏**。只要窗口宽不大于高（进场瞬间或任何转屏被拒/延迟），播放器就**永久卡死在顶部小窗页**。而旧版 `v1.10.9`（AetherEngine）无论横竖屏本来就是**整屏纯黑全屏播放画布**。
2. **【移植适配缺口 — 进场丢弃 `startsInLandscape` 参数】**：`v1.11.4`/`v1.11.6` 切到 `fullScreenCover` 后，`PlayerFullScreenCoverContent.onAppear` 传入了 `landscape: true`，但 `PlayerWindowController.enterInWindowPlayback(landscape:)` **完全忽略了该参数**（仅调 `allowAll()` + `matchDevice()`），导致哪怕在**原生 iOS 或 Gnoix 经典单开**下，竖持点击视频也永远先掉进「顶部小窗 + 下面信息页」，根本不会主动进入横屏全屏。
3. **【Code=101 兜底缺失 + 方向锁残留】**：在 Gnoix 多任务浮窗模式（`UISceneHostingScenePresenter`）下，点击右下角全屏按钮触发 `scene.requestGeometryUpdate` 立即返回 `UISceneErrorDomain Code=101`；`v1.11.6` 为解决 `v1.11.5` 启动秒退而回滚了全部兜底，收到 `101` 后仅写一条 `error101` 日志就结束——**既没有兜底进入全屏，还把 `AppDelegate.orientationLock` 遗留在 `.landscapeRight` 未恢复 `.allButUpsideDown`**（且未取消 500ms 核对 Task），连物理旋转也可能被卡住。

---

### 1.2 完整调用链与逐文件行号取证

```mermaid
flowchart TD
    U1["用户点击视频\nBrowserView.swift:662 .playerWindow(item: $target)"] --> W1["PlayerWindow.swift:1049-1055\nusesFullScreenCover == true\n→ fullScreenCover(item:) + landscape=nil"]
    W1 --> W2["PlayerWindow.swift:950-965\nPlayerFullScreenCoverContent.onAppear\n传 landscape = startsInLandscape (true)"]
    W2 --> W3["PlayerWindow.swift:325-346\nenterInWindowPlayback(landscape: true)\n【缺陷 A】丢弃 landscape 参数，只调 allowAll() + matchDevice()"]
    W3 --> P1["竖持手机 → 界面保持竖屏 (393×852)\nPlaybackControlsView.swift:371\nlandscape = full.size.width > full.size.height == false"]
    P1 --> P2["PlaybackControlsView.swift:382-390 & 1877\n顶部 16:9 小窗 (inlineHeight ~220pt)\n+ 下方 infoPage 信息页"]
    P2 --> U2["用户点击小窗右下角全屏按钮\nPlaybackControlsView.swift:2022\ntoggleOrientation(landscape: false)"]
    U2 --> U3["PlaybackControlsView.swift:4142\nPlayerWindowController.shared.setLandscape(true)"]
    U3 --> U4["PlayerWindow.swift:304-308\nwindow == nil → PlayerOrientation.setLandscape(true)"]
    U4 --> A1["AppDelegate.swift:52-80\ntoggle(currentlyLandscape: false) → apply(.landscapeRight, force: true)"]
    A1 --> A2["AppDelegate.swift:117-153\norientationLock = .landscapeRight\nrefreshControllers(scene)\nscene.requestGeometryUpdate(.landscapeRight)"]
    A2 -->|"原生 iOS / Gnoix 经典单开"| OK["若成功：窗口变 852×393 → landscape=true → 真正横屏全屏\n若全屏转场/子VC未刷：偶发被拒或需等重试"]
    A2 -->|"Gnoix 多任务浮窗"| E101["AppDelegate.swift:159-177\nUISceneErrorDomain Code=101\n【缺陷 B】直接 return，无兜底\n【缺陷 C】orientationLock 仍卡在 .landscapeRight\n【缺陷 D】500ms check Task 未取消"]
    E101 --> STUCK["窗口仍是 393×852 → full.size.width > height 仍为 false\n播放器永久卡在顶部小窗页，点全屏按钮无任何视觉变化"]
```

### 1.3 逐文件问题清单（对照 `git show 6b8e289` v1.10.9）

| 审查文件 | 精确行号 | 当前 v1.11.6 实际行为 | 对照 v1.10.9 (`6b8e289`) | 裁决 |
| :--- | :--- | :--- | :--- | :--- |
| `Sources/HPlayer/PlaybackControlsView.swift` | `L368-393`, `L1760-1878`, `L2022`, `L4142` | `landscape = full.size.width > full.size.height`；`!landscape` 时视频被裁到 `inlineHeight`（~220pt）+ 下方 `infoPage`；`toggleOrientation` 不改变任何本地全屏状态，只调 `setLandscape(!landscape)` | `6b8e289:LocalPlayerView.swift:176-248` 无小窗/信息页拆分，竖屏本身就是 `Color.black.ignoresSafeArea()` + 整屏 `PlayerSurfaceView` | **【核心主因 #1】** 原 HPlayer 把全屏完全等同于「窗口宽 > 高」，无独立全屏/旋转兜底 |
| `Sources/HPlayer/PlayerWindow.swift` | `L190-198`, `L304-308`, `L325-346`, `L950-970`, `L1049-1055` | `startsInLandscape = true`、`usesFullScreenCover = true`；但 `enterInWindowPlayback(landscape: true)` 只打印了 `wantLandscape=true`，未触发转横屏；`setLandscape` 在 `window == nil` 已直连 `PlayerOrientation.setLandscape` | `6b8e289:BrowserView.swift:667` 直接 `.fullScreenCover(item:)`，`LocalPlayerView.onAppear` 调 `allowAll()`（因本身就是全屏黑底） | **【主因 #2】** `enterInWindowPlayback` 丢弃 `landscape: true`，竖持打开必落小窗页；`setLandscape` 极性正常未传反 |
| `Sources/AppDelegate.swift` | `L8-11`, `L52-80`, `L115-192`, `L239-256` | `AppDelegate` 无分支返回 `orientationLock`；`toggle` 极性正确（`!landscape`→`currentlyLandscape: false`→`.landscapeRight`）；**但**：① `Code=101/100` 无 KVC/容器旋转兜底；② `101` 返回后未把 `orientationLock` 恢复为 `.allButUpsideDown`；③ 500ms 核对 Task 未取消；④ `refreshControllers` 未递归 `children`；⑤ 仅硬编码 `.landscapeRight` 不感知物理左右横放 | `6b8e289:AppDelegate.swift` 同样走 `PlayerOrientation.apply` + `requestGeometryUpdate`，无 `Code=101` 兜底（v1.10.9 在经典单开下未撞 101，且竖屏本身也是全屏） | **【主因 #3】** `Code=101` 无兜底 + 锁污染 + `refreshControllers` 漏刷子 VC 链 |
| `Sources/LocalPlayerView.swift` | `L19-20`, `L57-80`, `L246`, `L268`, `L380-388` | 薄包装层：承载 `PlaybackControlsView`，`closePlayer` 已支持 `dismissPlayerWindow ?? dismiss`，`needsRevealHold` 在 `window == nil` 时为 `false` 不阻塞起播 | 旧版自己实现全屏手势/控件与 `onAppear/onDisappear` 方向控制 | 无阻断性 Bug（天然兼容 `dismissPlayerWindow` 桥接） |
| `Sources/BrowserView.swift` | `L660-680` | `.playerWindow(item: $target)` 传 `landscape: nil`（走 `startsInLandscape = true`）；`playerCover(for:)` 已把 `.id(item.id)` 和 `.environment(playlistBridge)` 绑在 `LocalPlayerView` 上 | `6b8e289:BrowserView.swift:667` 无条件 `.fullScreenCover(item: $target)` | 调用方式正确，无需改动 `BrowserView.swift` |
| `Support/Info-xtool.plist` & `project.yml` | `Info-xtool.plist:29-34`, `project.yml:56-59` | 已含 `Portrait / LandscapeLeft / LandscapeRight`；**缺少 `UIRequiresFullScreen = true`** | 与 v1.10.9 相同，均缺 `UIRequiresFullScreen` | **【次要辅助】** 补 `UIRequiresFullScreen = true` 有助于 iPad/部分容器识别为全屏 App（但不能替代 Gnoix 多任务扩展的 101 兜底） |

### 1.4 已逐项排除的疑似误判（避免改错方向）

- **`toggleOrientation` 参数是否传反？** → **未传反**。竖屏小窗按钮（`PlaybackControlsView.swift:2022`）传 `landscape: false` → `setLandscape(!false)` = `setLandscape(true)` → `PlayerOrientation.toggle(currentlyLandscape: !true)` → `target = .landscapeRight`；横屏按钮（`L815`）传 `landscape: true` → `setLandscape(false)` → `target = .portrait`。
- **`PlayerWindowController.setLandscape` 在 cover 模式是否没触发 `PlayerOrientation`？** → **已触发**（`PlayerWindow.swift:305-307`：`if window == nil { PlayerOrientation.setLandscape(landscape); return }`）。
- **`isLandscapeWindow` 初始值是否错乱？** → **已修正**（`PlaybackControlsView.swift:324`：`!usesFullScreenCover && startsInLandscape` = `false`）。
- **`.statusBarHidden` / `.defersSystemGestures` / `.persistentSystemOverlays` 是否阻断旋转？** → **不会**。

### 1.5 为什么 `v1.11.5` 的 SwiftUI 伪横屏在 iOS 18.5 Gnoix 启动秒退（必须牢记的红线）

由 `docs/V1115_STARTUP_EXIT_PLAN.md` 的 Mach-O 字节级取证确认：
- 本机 xtool 链接 `iPhoneOS27.1.sdk`（`SwiftUICore 8.0.85`, `swift-abi-version: 7`），后处理仅改 `LC_BUILD_VERSION.sdk=26.2`，而真机是 **iOS 18.5**。
- `v1.11.5` 在 4,469 行的 `PlaybackControlsView.body` 外追加了 `ZStack` + SwiftUI `.rotationEffect(...)`，导致 Swift 放弃内联，首次在 `LC_DYLD_CHAINED_FIXUPS` 中生成 **3 个非弱（`weak=0`）`SwiftUICore` 外部符号**（`_RotationEffect` 相关）+ 1 个 `_UISceneErrorDomain`（`UIKit`），同时让 `__TEXT,__swift5_typeref` 暴涨 **+61,608 B**，最终在 iOS 18.5 Gnoix `dlopen` 绑定阶段静默退出。
- **硬性设计红线**：
  1. **绝不在 `PlaybackControlsView.body` 添加 `.rotationEffect` 或新增外层泛型容器**；
  2. **绝不直接引用 `UISceneErrorDomain` 常量**（一律用字符串字面量 `"UISceneErrorDomain"`）；
  3. **绝不引入任何新的 iOS 19+/26+/27+ SwiftUI/SwiftUICore 修饰符**；
  4. **所有旋转变换与动画下沉到纯 UIKit `UIViewController` + `UIView.transform = CGAffineTransform(rotationAngle:)`**，确保 `LC_DYLD_CHAINED_FIXUPS` **新增非弱外部符号数 = 0**、`__swift5_typeref` 增幅 < 4 KB。

---

## 二、最小确定性修复方案（双路径全覆盖 + 零新 SwiftUICore 符号）

### 2.1 总体架构：真实横屏优先 + 纯 UIKit 容器旋转兜底

```mermaid
flowchart TD
    ENTER["打开播放页\nPlayerFullScreenCoverContent.onAppear"] --> E0["t=0ms: PlayerOrientation.allowAll() + matchDevice()\n绝不在 fullScreenCover 350ms 滑入动画中途发几何更新"]
    E0 --> E1["t=420ms (防手动操作/退场竞态):\n若 startsInLandscape 且尚未横屏 → 请求进入横屏"]
    BTN["用户点击全屏/横屏按钮\nPlaybackControlsView.toggleOrientation"] --> R0["PlayerOrientation.setLandscape(true)"]
    E1 --> R0

    R0 --> C0{"当前 scene 已缓存\nCode=101 且 KVC 无效?"}
    C0 -->|"是 (0ms 快速通道)"| T3
    C0 -->|"否"| T1["【Tier 1 — 优先真实横屏】\n1. orientationLock = target (.landscapeRight/.landscapeLeft)\n2. refreshControllers(in: scene) (递归含 children)\n3. scene.requestGeometryUpdate(target)"]

    T1 --> T1R{"结果?"}
    T1R -->|"成功 (原生 iOS / Gnoix 经典单开)"| REAL["✅ 真实系统横屏全屏\nview.bounds 自动变为 852×393\nviewDidLayoutSubviews 自动确保 pseudoAngle=0"]
    T1R -->|"非 101 瞬态拒绝"| RETRY["250ms 重试 (最多 2 次，attempt 1 放宽至 .landscape)"]
    T1R -->|"\"UISceneErrorDomain\" code 101/100"| T2["【Tier 2 — 280ms 守卫 KVC 探测】\n1. 立即取消 500ms checkTask，零盲目重试\n2. 记录 scene 窗口模式诊断日志\n3. UIDevice KVC (0 → rawTarget) + attemptRotationToDeviceOrientation()"]

    T2 --> T2R{"280ms 后 scene 真实横屏?"}
    T2R -->|"是"| REAL
    T2R -->|"否 (Gnoix 多任务浮窗锁死场景方向)"| CLEAN["1. 缓存 deniedSceneID\n2. KVC 复位 .portrait\n3. orientationLock 恢复 .allButUpsideDown (不锁死物理旋转)"]
    CLEAN --> T3["【Tier 3 — 纯 UIKit CGAffineTransform 容器旋转】\nPlayerRotatableContainerViewController:\nhostingController.view.bounds = (H, W)\nhostingController.view.transform = CGAffineTransform(rotationAngle: ±π/2)\nUIView.animate(0.25s) 平滑过渡"]
    T3 --> PSEUDO["✅ Gnoix 多任务 100% 横屏全屏\n• full.size 自然为 (852, 393)，landscape == true\n• MPVMetalLayer 1:1 GPU 合成，零改动\n• 安全区从父容器精确映射，避让灵动岛/Home 条\n• 手势/进度条/弹出层/HUD 全部随 UIView 旋转\n• 零新增 SwiftUICore 非弱符号"]
```

### 2.2 为什么「纯 UIKit `PlayerRotatableContainerViewController` + `CGAffineTransform`」完胜 `v1.11.5` SwiftUI 方案？

| 对比维度 | `v1.11.5` SwiftUI `.rotationEffect`（已回滚） | 本方案：纯 UIKit `PlayerRotatableContainerViewController` |
| :--- | :--- | :--- |
| **新增非弱 `SwiftUICore` 符号** | **3 个**（`_RotationEffect`），导致 iOS 18.5 `dlopen` 闪退 | **0 个**（复用仓库已有的 `UIViewControllerRepresentable` + `UIHostingController<AnyView>` + `CGAffineTransform`） |
| **`__swift5_typeref` 体积增量** | **+61,608 B**（包住巨型 `PlaybackControlsView.body`） | **≈ 0 B**（`PlaybackControlsView.body` 类型树零改动） |
| **`PlaybackControlsView` 侵入度** | 修改 175 行（外层 `ZStack` + 宽高互换 + 旋转修饰符） | **仅改 3 处共 ~6 行**（订阅状态 + `systemInsets` 1 行 + 传 `useViewBoundsForEdges` 1 行） |
| **`MPVMetalLayer` 渲染** | 依赖 SwiftUI 合成层旋转 | `PlayerVideoViewController` 收到真实 `bounds = (H, W)`，`scale = 1:1`，CoreAnimation GPU 零开销硬件合成 |
| **手势 / `UISlider` / 按钮 / 弹出层** | 需改 `PlaybackGestureSurface` 3 处 `window.bounds` | UIKit `hitTest` 自动对 `transform` 求逆矩阵；同样只需改 `PlaybackGestureSurface` 3 处 `window.bounds`（零外部符号）；`PlaybackControlsView` 内零 `.sheet`/`.alert`，全部玻璃弹出层与 `.hudHost(.player)` 都在旋转容器内随动 |
| **双重旋转防护（90°+90°）** | 依赖异步 SwiftUI `.onChange` | 在 UIKit `viewDidLayoutSubviews()` **同步检查** `view.bounds.width > view.bounds.height`，一旦真实横屏立刻归零 `transform = .identity`，数学上杜绝双重旋转 |
| **安全区精准度** | 依赖 SwiftUI `geometry.safeAreaInsets` | 直接读未旋转父容器 `view.safeAreaInsets`（并兼容非全屏浮窗与 `window.safeAreaInsets` 相交计算），精确映射 `+90° / -90°` 后的 `leading / trailing` |

### 2.3 跨 `UIViewControllerRepresentable → UIHostingController<AnyView>` 边界的 4 个必保不变量

1. **关闭通道（`dismiss`）**：子 `UIHostingController` 内无法直接调用外层 `fullScreenCover` 的 `@Environment(\.dismiss)` → 在 `PlayerFullScreenCoverContent` 读取外层 `@Environment(\.dismiss)`，通过**已存在的 `\.dismissPlayerWindow` 环境键**注入给子视图；`LocalPlayerView.swift:383-387` 已有 `if let dismissPlayerWindow { dismissPlayerWindow() } else { dismiss() }`，**无需改 `LocalPlayerView.swift`**。
2. **外观与环境值（`colorScheme` / `playlistBridge`）**：`BrowserView.swift:679` 已把 `.environment(playlistBridge)` 附着在传入的 `inner()` 上；外层 `PlayerFullScreenCoverContent` 再把 `@Environment(\.colorScheme)` 透传给子视图，并同步 `hostingController.overrideUserInterfaceStyle`；`.hudHost(.player)` 放在子 `UIHostingController` 内，让全局 Toast 同样跟随 90° 旋转。
3. **系统栏位（状态栏 / Home 条 / 底边手势延迟）**：SwiftUI 的 `.statusBarHidden` / `.defersSystemGestures` / `.persistentSystemOverlays` 需作用在 `fullScreenCover` 的外层呈现 VC 上 → 在 `PlayerOrientationState` 维护 `isFullscreenChrome: Bool`（由 `PlaybackControlsView` 在 `landscape` 变化时同步）与 `hidesSystemOverlays: Bool`（由 `controlsVisible` 同步），在 `PlayerFullScreenCoverContent` 外层同步挂载 `.statusBarHidden(orientationState.isFullscreenChrome)`、`.defersSystemGestures(on: orientationState.isFullscreenChrome ? .bottom : [])`、`.persistentSystemOverlays(orientationState.hidesSystemOverlays ? .hidden : .automatic)`；同时 `PlayerRotatableContainerViewController` 覆写 `childForStatusBarHidden` / `childForHomeIndicatorAutoHidden` / `childForScreenEdgesDeferringSystemGestures` 指向 `hostingController`。
4. **防状态修改环路（无 "Modifying state during view update"）**：`PlayerRotatableContainerViewController` 通过 Combine `AnyCancellable` 直接订阅 `PlayerOrientationState.shared.$pseudoAngle` 驱动 UIKit 旋转动画；计算出的 `pseudoSafeAreaInsets` 仅在变化超过 `0.5pt` 时通过 `DispatchQueue.main.async` 写回 `PlayerOrientationState.shared`，彻底避免在 `viewDidLayoutSubviews()` 期间同步触发 SwiftUI 状态刷新；且 `LocalPlayerView` 的 `@StateObject private var playback` 在旋转切换全程保持同一结构身份，**不断流、不黑屏、不重建 mpv**。

---

## 三、改动文件、函数与关键伪代码

共涉及 **4 个核心 Swift 文件 + 2 个可选 plist/工程配置**（均不触碰 `MPVEngine.swift`、`PlaybackController.swift`、`LocalStreamProxy.swift`、`LocalPlayerView.swift`、`BrowserView.swift`）：

| # | 文件 | 改动职责 | 外部符号增量 |
| :-: | :--- | :--- | :--- |
| 1 | `Sources/AppDelegate.swift` | 新增 `PlayerOrientationState`；修复 `PlayerOrientation`（`refreshControllers` 递归 `children`、`error101` 恢复 `orientationLock` + 取消 `checkTask`、Tier 2 280ms KVC 探测、Tier 3 触发与缓存、`resetOnExit`） | **0**（沿用 `"UISceneErrorDomain"` 字面量） |
| 2 | `Sources/HPlayer/PlayerWindow.swift` | 新增纯 UIKit `PlayerRotatableContainerViewController` + `PlayerRotatableContainer`；改造 `PlayerFullScreenCoverContent` 托管容器与状态栏/关闭桥接；修复 `enterInWindowPlayback(landscape:)` 延迟 420ms 自动横屏；对齐 `willClose()` / `exitInWindowPlayback()` 平滑退场 | **0**（全为 iOS 13 前 UIKit API + 既有 `UIHostingController<AnyView>`） |
| 3 | `Sources/HPlayer/PlaybackControlsView.swift` | 极小改动（~10 行）：订阅 `PlayerOrientationState.shared`；`systemInsets` 在伪横屏时取 `pseudoSafeAreaInsets`；`PlaybackGestureSurface` 传入 `useViewBoundsForEdges`；同步 `isFullscreenChrome` / `hidesSystemOverlays`；**零 `.rotationEffect`、零外层 `ZStack`** | **0**（`body` 返回类型不变） |
| 4 | `Sources/HPlayer/PlaybackGestureSurface.swift` | 新增 `useViewBoundsForEdges: Bool = false`，伪横屏下 3 处边缘防误触改用 `view.bounds` 与 `touch.location(in: view)` | **0**（已在 `v1.11.5` 取证确认 0 增量） |
| 5 | `Support/Info-xtool.plist` & `project.yml`（辅助） | 补充 `UIRequiresFullScreen = true` | **0**（纯 plist 元数据） |

---

### 3.1 `Sources/AppDelegate.swift`

**修改函数 / 类型**：
- 新增 `@MainActor final class PlayerOrientationState: ObservableObject`
- 更新 `PlayerOrientation.toggle` / `apply` / `requestOrientation` / `retryOrientation` / `refreshControllers`
- 新增 `PlayerOrientation.handleGeometryError` / `attemptKVCFallbackThenPseudo` / `clearPseudoLandscapeIfNeeded` / `resetOnExit` / `preferredLandscapeMask` / `preferredPseudoAngle` / `logSceneDiagnostics`

```swift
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
    }
}
```

`PlayerOrientation` 关键改动骨架：

```swift
@MainActor
enum PlayerOrientation {
    private static var lastToggleAt = Date.distantPast
    private static var generation = 0
    private static var retriedAttempt = -1
    private static var retryTask: Task<Void, Never>?
    private static var checkTask: Task<Void, Never>?
    /// 当前 scene 生命周期内已确认「101/100 且 KVC 无效」的场景，后续切全屏 0ms 直达 UIKit 容器旋转
    private static var deniedSceneID: ObjectIdentifier?
    private static var usedKVCInSession = false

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

    static func toggle(currentlyLandscape: Bool? = nil) {
        guard let scene = currentScene() else {
            DebugLog.shared.recordOrientation("toggle", "no scene → ignored")
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastToggleAt) > 0.45 else { return }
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

    static func apply(_ mask: UIInterfaceOrientationMask, force: Bool) {
        DebugLog.shared.recordOrientation("apply", "target=\(maskName(mask)) force=\(force)")
        AppDelegate.orientationLock = mask
        generation += 1
        let token = generation
        retriedAttempt = -1
        retryTask?.cancel(); retryTask = nil
        checkTask?.cancel(); checkTask = nil

        guard let scene = currentScene() else { return }
        refreshControllers(in: scene)
        guard force else { return }
        requestOrientation(mask, token: token, attempt: 0)

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard token == generation, let scene = currentScene() else { return }
            refreshControllers(in: scene)
        }
    }

    private static func requestOrientation(_ mask: UIInterfaceOrientationMask, token: Int, attempt: Int) {
        guard let scene = currentScene() else { return }
        // 第 2 次尝试（attempt == 1）若请求单向横屏失败，放宽为 .landscape 增加原生/经典单开成功率
        let reqMask: UIInterfaceOrientationMask = (attempt == 1 && !mask.contains(.portrait)) ? .landscape : mask
        DebugLog.shared.recordOrientation("request", "target=\(maskName(reqMask)) attempt=\(attempt) token=\(token)")

        scene.requestGeometryUpdate(.iOS(interfaceOrientations: reqMask)) { error in
            let nsError = error as NSError
            let domain = nsError.domain
            let code = nsError.code
            let desc = nsError.localizedDescription
            Task { @MainActor in
                handleGeometryError(domain: domain, code: code, description: desc,
                                    mask: mask, token: token, attempt: attempt)
            }
        }

        checkTask?.cancel()
        checkTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, token == generation else { return }
            if isSatisfied(mask) {
                DebugLog.shared.recordOrientation("check", "target=\(maskName(mask)) attempt=\(attempt) satisfied")
                return
            }
            retryOrientation(mask, token: token, attempt: attempt)
        }
    }

    private static func handleGeometryError(domain: String, code: Int, description: String,
                                            mask: UIInterfaceOrientationMask, token: Int, attempt: Int) {
        // 严格使用字符串字面量，杜绝引入非弱符号 _UISceneErrorDomain
        let isWindowingDenied = (domain == "UISceneErrorDomain") && (code == 101 || code == 100)
        DebugLog.shared.recordOrientation("error", "target=\(maskName(mask)) attempt=\(attempt) domain=\(domain) code=\(code) \(description.prefix(80))")
        guard token == generation else { return }
        guard isWindowingDenied else {
            retryOrientation(mask, token: token, attempt: attempt)
            return
        }
        guard let scene = currentScene() else { return }
        logSceneDiagnostics(scene)

        // 立即短路 500ms 核对与无效重试
        retriedAttempt = attempt
        checkTask?.cancel(); checkTask = nil
        retryTask?.cancel(); retryTask = nil

        let wantLandscape = !mask.contains(.portrait)
        guard wantLandscape else {
            AppDelegate.orientationLock = .portrait
            return
        }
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

        retryTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled, token == generation else { return }
            if isSatisfied(mask) {
                DebugLog.shared.recordOrientation("kvc", "satisfied → real landscape")
                return
            }
            // KVC 无效：缓存当前 scene、复位 KVC、恢复 .allButUpsideDown（不锁死物理旋转），切入 UIKit 容器旋转
            deniedSceneID = ObjectIdentifier(scene)
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
            usedKVCInSession = false
            AppDelegate.orientationLock = .allButUpsideDown
            refreshControllers(in: scene)

            let angle = preferredPseudoAngle()
            DebugLog.shared.recordOrientation("pseudo", "enter angle=\(Int(angle * 180 / .pi)) (err101+kvc_failed)")
            PlayerOrientationState.shared.enterPseudoLandscape(radians: angle)
        }
    }

    /// 递归刷新整条 VC 链（包含 presentedViewController 与 children），确保 fullScreenCover + 嵌入容器全员重查方向
    private static func refreshControllers(in scene: UIWindowScene) {
        func refreshTree(_ vc: UIViewController) {
            vc.setNeedsUpdateOfSupportedInterfaceOrientations()
            for child in vc.children { refreshTree(child) }
            if let presented = vc.presentedViewController { refreshTree(presented) }
        }
        for window in scene.windows {
            if let root = window.rootViewController { refreshTree(root) }
        }
    }
}
```

---

### 3.2 `Sources/HPlayer/PlayerWindow.swift`

**修改函数 / 新增类型**：
1. 新增 `final class PlayerRotatableContainerViewController: UIViewController`（纯 UIKit `CGAffineTransform` 旋转宿主，内部持有一个 `UIHostingController<AnyView>`）
2. 新增 `private struct PlayerRotatableContainer: UIViewControllerRepresentable`
3. 更新 `PlayerFullScreenCoverContent`：接入 `PlayerRotatableContainer`、透传 `dismiss` 与 `colorScheme`、同步外层系统栏位修饰符
4. 更新 `PlayerWindowController.enterInWindowPlayback(landscape:)`：支持 **420ms 模态转场稳定后自动横屏**（可被用户手动点击取消，不冲突）
5. 更新 `PlayerWindowController.setLandscape(_:)`：手动点击时递增值取消挂起的自动横屏任务
6. 更新 `PlayerWindowController.willClose()` / `exitInWindowPlayback()`：伪横屏关闭时保持旋转完成 300ms 淡出，`onDisappear` 统一 `PlayerOrientation.resetOnExit`

```swift
import Combine // 仅新增 Combine 用于订阅 PlayerOrientationState.$pseudoAngle（已在 PlaybackController/HPlayerCompat 链接）

/// 纯 UIKit 旋转容器（零 SwiftUI .rotationEffect，零新增非弱 SwiftUICore 符号）。
/// 当系统/宿主拒绝真实转屏（Code=101）时，通过交换子 UIHostingController 的 bounds (H×W)
/// 并施加 CGAffineTransform(rotationAngle: ±π/2) 实现完整横屏全屏播放。
final class PlayerRotatableContainerViewController: UIViewController {
    private let hostingController: UIHostingController<AnyView>
    private var pseudoAngle: CGFloat = 0
    private var cancellable: AnyCancellable?
    private var lastPublishedInsets = EdgeInsets()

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

        addChild(hostingController)
        hostingController.view.backgroundColor = .clear
        // 由 viewDidLayoutSubviews 直接管理 bounds/center/transform，关闭 autoresizing 避免与非单位矩阵冲突
        hostingController.view.translatesAutoresizingMaskIntoConstraints = true
        hostingController.view.autoresizingMask = []
        view.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)

        pseudoAngle = PlayerOrientationState.shared.pseudoAngle
        cancellable = PlayerOrientationState.shared.$pseudoAngle
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newAngle in
                self?.setPseudoAngle(newAngle, animated: true)
            }
    }

    func updateRootView(_ rootView: AnyView, userInterfaceStyle: UIUserInterfaceStyle) {
        hostingController.overrideUserInterfaceStyle = userInterfaceStyle
        hostingController.rootView = rootView
    }

    private func setPseudoAngle(_ angle: CGFloat, animated: Bool) {
        guard abs(angle - pseudoAngle) > 0.01 else { return }
        pseudoAngle = angle
        let apply = {
            self.layoutHostedView()
            self.hostingController.view.layoutIfNeeded()
        }
        if animated && view.window != nil && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                apply()
            }
        } else {
            apply()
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
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        publishRotatedSafeAreaIfNeeded()
    }

    private func layoutHostedView() {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        let isPseudo = abs(pseudoAngle) > 0.01 && size.width <= size.height
        let targetSize = isPseudo ? CGSize(width: size.height, height: size.width) : size
        hostingController.view.transform = isPseudo ? CGAffineTransform(rotationAngle: pseudoAngle) : .identity
        hostingController.view.bounds = CGRect(origin: .zero, size: targetSize)
        hostingController.view.center = CGPoint(x: size.width / 2, y: size.height / 2)
    }

    /// 计算容器在屏幕/窗口中的有效安全区，并按 pseudoAngle (+90°/-90°) 旋转映射给 SwiftUI 布局层
    private func publishRotatedSafeAreaIfNeeded() {
        let isPseudo = abs(pseudoAngle) > 0.01 && view.bounds.width <= view.bounds.height
        guard isPseudo else { return }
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
```

`PlayerFullScreenCoverContent` 与 `PlayerWindowController` 生命周期对齐：

```swift
private struct PlayerFullScreenCoverContent<Inner: View>: View {
    let landscape: Bool?
    let inner: () -> Inner
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var hostScheme
    @ObservedObject private var orientationState = PlayerOrientationState.shared

    init(landscape: Bool?, @ViewBuilder inner: @escaping () -> Inner) {
        self.landscape = landscape
        self.inner = inner
    }

    var body: some View {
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
        // 把状态栏 / 底边手势延迟 / Home 指示条同步挂在 fullScreenCover 外层宿主上
        .statusBarHidden(orientationState.isFullscreenChrome)
        .defersSystemGestures(on: orientationState.isFullscreenChrome ? .bottom : [])
        .persistentSystemOverlays(orientationState.hidesSystemOverlays ? .hidden : .automatic)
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
```

`PlayerWindowController` 内部 3 处关键修复：

```swift
// 新增字段：记录挂起的进场自动横屏任务，便于用户手动点击或退出时立即取消
private var inWindowAutoLandscapeTask: Task<Void, Never>?

// 1) setLandscape(_:): 手动点击取消挂起的进场自动横屏，避免二次触发
func setLandscape(_ landscape: Bool) {
    if window == nil {
        inWindowAutoLandscapeTask?.cancel()
        inWindowAutoLandscapeTask = nil
        PlayerOrientation.setLandscape(landscape)
        return
    }
    ...
}

// 2) enterInWindowPlayback(landscape:): 修复「丢弃 landscape 参数」问题
func enterInWindowPlayback(landscape: Bool) {
    abandonExit()
    inWindowAutoLandscapeTask?.cancel()
    inWindowAutoLandscapeTask = nil
    PlayerOrientationState.shared.exitPseudoLandscape()
    inWindowSessionActive = true
    inWindowSessionID += 1
    let session = inWindowSessionID
    ...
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

// 3) willClose() & exitInWindowPlayback(): 伪横屏平滑淡出后再复位，避免关闭瞬间闪回竖屏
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
        exitInWindowPlayback()
        return false
    }
    ...
}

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
    guard window == nil, exitingWindow == nil else { return }
    let needForce = PlayerOrientation.isLandscape
    let wasPseudo = PlayerOrientationState.shared.isPseudoLandscape
    guard wasActive || needForce || wasPseudo || AppDelegate.orientationLock != .portrait else { return }
    DebugLog.shared.recordOrientation("exit", "forcePortrait=\(needForce) wasPseudo=\(wasPseudo)")
    PlayerOrientation.resetOnExit(forcePortrait: needForce)
}
```

> **关于「打开即自动横屏（420ms）」的体验说明**：若产品希望「竖持打开仍先停留在竖屏小窗页，仅在用户点击全屏按钮或物理横持时才进入横屏」，只需去掉上面 `if landscape { inWindowAutoLandscapeTask = ... }` 这 10 行即可——点击右下角全屏按钮依然 100% 走 Tier 1 → Tier 2 → Tier 3 进入全屏。**推荐默认保留 420ms 自动横屏**，因为用户反馈明确期望点击视频或全屏按钮即可真正进入横屏全屏，且对齐 HPlayer 原 `startsInLandscape = true` 设计。

---

### 3.3 `Sources/HPlayer/PlaybackControlsView.swift`（零 `.rotationEffect`，零类型膨胀）

仅修改 4 处极小行段（不改动外层 `GeometryReader` / `ZStack` 视图树结构）：

```swift
// 1) Line 324 附近：新增观测状态
@ObservedObject private var orientationState = PlayerOrientationState.shared

// 2) Line 369：伪横屏时使用 UIKit 容器映射后的精确安全区，正常模式原样使用 geometry.safeAreaInsets
let systemInsets = orientationState.isPseudoLandscape
    ? orientationState.pseudoSafeAreaInsets
    : geometry.safeAreaInsets
// 注意：full.size 已经由 UIKit 容器交换为 (852, 393)，所以
//   let landscape = full.size.width > full.size.height
//   let layoutSize = full.size
// 全部原封不动！零 .rotationEffect！

// 3) Lines 448-458：把横屏态和控制栏显隐同步给外层 fullScreenCover 宿主（用于系统状态栏/底边手势）
.onAppear {
    isLandscapeWindow = landscape
    orientationState.isFullscreenChrome = landscape
    orientationState.hidesSystemOverlays = !controlsVisible
}
.onChange(of: landscape) { isLandscape in
    isLandscapeWindow = isLandscape
    orientationState.isFullscreenChrome = isLandscape
    ...
}
.onChange(of: controlsVisible) { visible in
    orientationState.hidesSystemOverlays = !visible
    if !visible { popover = nil; showPortraitMore = false }
}

// 4) Line 1813（videoLayer 内 PlaybackGestureSurface）：透传局部坐标开关
PlaybackGestureSurface(
    ...,
    useViewBoundsForEdges: orientationState.isPseudoLandscape,
    onTap: handleSingleTap,
    ...
)
```

---

### 3.4 `Sources/HPlayer/PlaybackGestureSurface.swift`

与 `docs/ORIENTATION_ERR101_PLAN.md` 4.3 节相同（已在 `v1.11.5` 实测确认 **0 新增外部符号**）：
1. `PlaybackPanGestureRecognizer` 新增 `var useViewBoundsForEdges: Bool = false`；
2. `recordPrimaryTouch`（`L805-819`）与 `isInBezelEdge`（`L828-836`）：当 `useViewBoundsForEdges == true` 时改用 `touch.location(in: view)` 与 `view.bounds`；
3. `PlaybackGestureSurface` 新增 `var useViewBoundsForEdges: Bool = false`，在 `makeUIView` / `updateUIView` 同步到 `panRecognizer`；
4. `Coordinator.gestureRecognizer(_:shouldReceive:)`（`L988-996`）：当 `parent.useViewBoundsForEdges == true` 时传 `touch.location(in: view)` 与 `view.bounds`。

---

### 3.5 `Support/Info-xtool.plist` & `project.yml`（辅助加固）

在 `Support/Info-xtool.plist` 与 `project.yml` 的 `info.properties` 中补加：
```xml
<key>UIRequiresFullScreen</key>
<true/>
```
（纯 plist 元数据，零 Mach-O 符号影响；在 iPad 兼容模式和部分容器宿主下避免将客态误判为可分屏窗口，减少触发 Code=101 的概率。）

---

## 四、验证点与门禁检查清单

### 4.1 构建前与构建后自动化门禁（Ubuntu / xtool，必须全部通过才能上机）

1. **xtool 编译通过**：`xtool dev build -c release --ipa` 零编译错误。
2. **【红线门禁】Mach-O 零新增非弱外部符号检查**（对照已验证可启动的 `v1.11.4` / `v1.11.6` 主二进制）：
   - 核对 `LC_DYLD_CHAINED_FIXUPS` 中所有 `weak == 0` 外部绑定：
     - **不得出现任何新增 `SwiftUICore` 符号**（尤其不得出现 `_RotationEffect`）；
     - **不得出现 `_UISceneErrorDomain`**；
     - 新增非弱外部符号数必须为 **`0`**；
   - 核对 `__TEXT,__swift5_typeref` 增量 **< 4 KB**（`v1.11.5` 曾暴涨 +61.6 KB）；
   - 核对 `Info.plist` 包含 `UISupportedInterfaceOrientations`（3 项）与 `UIRequiresFullScreen = true`。
3. **逻辑单元测试**：现有 `Tests/` 脚本通过，并补充 `PlayerOrientation` 状态机单测（`101` 恢复 `.allButUpsideDown`、取消 `checkTask`、缓存 `deniedSceneID`、退场 `resetOnExit`）。

### 4.2 真机验证矩阵（iOS 18.5 · Gnoix 经典单开 & 多任务浮窗）

| # | 验证场景 | 预期结果 | 日志判据（设置 → 日志查询 → 搜 `orientation`） |
| :-: | :--- | :--- | :--- |
| 1 | **冷启动回归（多任务 + 经典单开）** | 两种模式均秒开进入主界面，无 1.67s 静默退出 | 无崩溃、无 dlopen 拒载 |
| 2 | **Gnoix 经典单开 / 原生 iOS：竖持打开视频** | 约 0.42s 后自动转入**真实系统横屏全屏**（非小窗、无状态栏、视频铺满） | `[enter]` → `[apply] target=landscapeRight` → `[check] satisfied`；**无 `[kvc]` / `[pseudo]`** |
| 3 | **Gnoix 经典单开：横竖屏按钮往返切换** | 横屏点退出全屏 → 切回竖屏小窗 + 信息页；点右下角全屏按钮 → 立即切回真实横屏 | `[toggle]` → `[check] satisfied` |
| 4 | **Gnoix 多任务浮窗（Code=101）：打开视频 & 点击全屏按钮** | 首次遇到 Code=101 后 ≤0.3s 自动进入全屏横屏（若 KVC 有效则真横屏，否则 UIKit `CGAffineTransform` +90° 全屏）；后续再切横竖屏 **0ms 即时响应** | `[error] code=101` → `[scene]` → `[kvc] sent` → `[pseudo] enter angle=90`（或 `[kvc] satisfied`） |
| 5 | **UIKit 旋转全屏核心交互验收** | ① 16:9 / 2.35:1 画面 1:1 清晰无裁切/黑框，切换画面比例正常；② 顶栏/底栏按钮避让灵动岛与 Home 条；③ 沿画面横向左右滑=快进退、左侧上下滑=亮度、右侧上下滑=音量、长按=倍速、双击左右=快进退、拖金色进度条精准跟手；④ 倍速/字幕/选集/比例/更多玻璃弹出层位置与方向全部正确；⑤ 全局 HUD 提示方向正确 | 无手势轴向错乱、无边缘误拦 |
| 6 | **防双重旋转与物理旋转恢复** | 若在伪横屏下窗口真实变为横屏（如切回单开或宿主放行旋转），UIKit 旋转瞬间归零，绝不出现 180° 倒置或 90°+90° 双重旋转 | `[pseudo] cleared (real landscape active)` |
| 7 | **横屏关闭 & 选集切换** | ① 伪横屏点左上关闭 → 保持横屏柔和淡出 300ms 后关闭，不先闪回竖屏，回云盘列表锁定竖屏；② 播放中通过选集切下一集 → 保持横屏不黑屏不断流 | `[exit] forcePortrait=... wasPseudo=true` → 首页锁 `.portrait` |
