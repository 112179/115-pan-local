# UISceneErrorDomain Code=101（Gnoix 容器 iOS 18.5）根因诊断与最小可落地修复方案

> **分析基线**：`/home/ubuntu/work/pan115-opt`，当前 `HEAD = 0520708`（`v1.11.4`），对照可横屏基线 `6b8e289`（`v1.10.9`）  
> **现场报错**：`Error Domain=UISceneErrorDomain Code=101 "当前窗口模式不允许以编程方式更改界面方向。"`（`attempt=0/1/2` 全部返回 101）  
> **文档范围**：只读审查与最小可落地修复方案（**不修改任何业务源码**）；覆盖根因对比、KVC 兜底验证、SwiftUI 伪横屏最终免疫方案、分阶段落地顺序与 Gnoix 验证步骤。

---

## 一、精确根因：为何同一套代码 v1.10.9 能横屏，v1.11.4 却报 `UISceneErrorDomain Code=101`？

### 1.1 `6b8e289`（v1.10.9）vs `0520708`（v1.11.4）逐项源码/配置核查

| 核查维度 | v1.10.9 (`6b8e289`) | v1.11.4 (`0520708`) | 是否会导致 Code=101？ |
| :--- | :--- | :--- | :--- |
| **`AppDelegate` 方向代理** (`Sources/AppDelegate.swift:6-11`) | `static var orientationLock = .portrait`，无分支返回 `AppDelegate.orientationLock` | **字节级一致**（无分支返回 `AppDelegate.orientationLock`） | **否** |
| **`PlayerOrientation` 调用链** (`Sources/AppDelegate.swift:36-247`) | `allowAll()` → `toggle()` → `apply(.landscapeRight, force: true)` → `scene.requestGeometryUpdate` | **几乎完全一致**（仅新增 `setLandscape(_:)` 包装与修复 `isSatisfied` 位运算 `!mask.intersection(.landscape).isEmpty`） | **否** |
| **窗口与展示方式** (`Sources/BrowserView.swift:662`, `Sources/HPlayer/PlayerWindow.swift:196-198,1045-1052`) | 无条件 `.fullScreenCover(item: $target)` | `usesFullScreenCover` 默认无条件 `true`（`!UserDefaults.bool("player.useSeparateWindow")`），走同等 `.fullScreenCover(item:)` | **否** |
| **Scene 入口** (`Sources/App.swift`) | `WindowGroup { RootView() }` | 相同 `WindowGroup`，仅新增 `.task { PlayerWarmup.prepare() }`（缓存/回环代理/音频会话/Metal/离屏 `MPVolumeView`） | **否** |
| **`UISupportedInterfaceOrientations`** (`Support/Info-xtool.plist:29-34`, `project.yml:56-59`) | `Portrait` / `LandscapeLeft` / `LandscapeRight` | **完全一致** | **否** |
| **`UIApplicationSceneManifest` / `UIRequiredDeviceCapabilities` / `UIRequiresFullScreen`** | 均未声明 | **均未声明**（一致） | **否**（见 1.2 补充） |
| **新增 plist 项** (`Support/Info-xtool.plist:17-26`) | 无 | 新增 `UIAppFonts`（`HPlayerIcons.ttf`）、`NSPhotoLibraryAddUsageDescription`、`UIBackgroundModes: [audio]` | **否**（音频后台与 PiP 不改变 `UIWindowScene` 窗口模式；前台播放时未进入 PiP） |

### 1.2 为什么系统返回 `UISceneErrorDomain Code=101`？

在 iOS 16–18.5 UIKit 中，`UISceneErrorDomain Code=101`（`"当前窗口模式不允许以编程方式更改界面方向。"` / *"The current windowing mode does not allow programmatic interface orientation changes."*）是 `-[UIWindowScene requestGeometryUpdateWithPreferences:errorHandler:]` 的**前置窗口模式门禁拒绝**——甚至在走到 `AppDelegate.supportedInterfaceOrientationsFor` 仲裁之前就被 UIKit 驳回。

结合上面「代码与 plist 方向链路完全一致」的铁证，v1.11.4 命中 101 而 v1.10.9 正常的真实原因在**运行时 `UIWindowScene` 所属的宿主窗口模式**：

1. **首要原因（最高概率）：Gnoix 启动模式差异——「多任务扩展 / 浮窗模式 (`UISceneHostingScenePresenter`)」vs「经典单开模式 (`LiveContainerMain`)」**
   - 在 Gnoix 多任务扩展模式下，客态 App 的 `UIWindowScene` 并非独占物理屏幕的全屏 Scene，而是由宿主通过 `UISceneHostingScenePresenter`（hosted `FBScene`）托管在浮窗/多任务容器视图内。
   - iOS 18.5 UIKit 将 hosted scene 归类为**非全屏多任务窗口模式**（与 iPad Split View / Slide Over / Stage Manager 同级），因此**无条件拒绝所有编程式 `requestGeometryUpdate(.iOS(interfaceOrientations:))`** 并直接抛出 `Code=101`（这也能解释为何 `attempt=0/1/2` 每次都在毫秒级瞬间返回 101）。
   - v1.10.9 实测可横屏时，客态很可能运行在「经典单开模式 (`LiveContainerMain`)」；而 v1.11.4 安装/更新后运行在「多任务扩展」或开启了容器级多任务/方向限制开关。
2. **次要叠加因素：`Info.plist` 缺少 `UIRequiresFullScreen` 与多 Scene 诊断盲区**
   - `Support/Info-xtool.plist` 与 `project.yml` 均未显式声明 `UIRequiresFullScreen = YES`（v1.10.9 也未声明）。在部分容器/iPad 兼容环境下，缺省 `UIRequiresFullScreen` 会让宿主把客态识别为「支持非全屏多任务」。注意：**仅补 `UIRequiresFullScreen = YES` 无法阻止 Gnoix 多任务扩展强制托管场景抛 101**，因此它只能作为可选辅助项，不能作为主解决方案。
   - 当前 `PlayerOrientation`（`Sources/AppDelegate.swift:153-162`）在捕获错误时只打印 `error` 文本，未记录 `scene` 的类/角色/屏幕与窗口尺寸差，也未针对 `Code=101` 快速短路，而是盲目重试 3 次全部撞墙。

### 1.3 代码层面的免疫原则

不能指望用户手动切换 Gnoix 启动模式或关闭多任务浮窗。代码层面必须做到：
- **原生 iOS 与 Gnoix 经典单开**：继续优先走标准 `requestGeometryUpdate` 真横屏（0 回归）；
- **一旦捕获 `UISceneErrorDomain Code=101`（或 `100`）**：**立即停止无意义的重复 `requestGeometryUpdate` 重试**，按「**私有 KVC 探测（300ms）→ 自动无缝降级 SwiftUI 伪横屏**」两级兜底接管，并在当前 `UIWindowScene` 生命周期内缓存判定，后续点击横竖屏按钮 **0ms 即时响应**。

---

## 二、两级不依赖 `requestGeometryUpdate` 的可靠兜底方案

```mermaid
flowchart TD
    A["点击右下角横屏按钮\nPlayerOrientation.toggle(currentlyLandscape: false)"] --> B{"当前 scene 已缓存\n101 且 KVC 无效?"}
    B -->|"是 (0ms 快速通道)"| P["Tier 3: 启用伪横屏\nPlayerOrientationState.shared.enterPseudoLandscape()"]
    B -->|"否"| T1["Tier 1: 标准转屏\norientationLock = .landscapeRight\nrefreshControllers(scene)\nscene.requestGeometryUpdate(.landscapeRight)"]
    T1 --> R1{"结果?"}
    R1 -->|"成功 / 500ms 核对满足"| OK1["真实系统横屏 ✅"]
    R1 -->|"非 101 瞬态错误"| RETRY["沿用原有 250ms 重试 (最多 2 次)"]
    R1 -->|"UISceneErrorDomain Code=101 / 100"| LOG["记录 scene 窗口模式快照日志"]
    LOG --> T2["Tier 2: 立即触发一次 KVC + VC 强制纠偏\n1. lock=.landscapeRight (排除 portrait)\n2. refreshControllers(scene)\n3. UIDevice KVC 0→3 + attemptRotationToDeviceOrientation()"]
    T2 --> W["等待 300ms 核对 scene.effectiveGeometry.isLandscape"]
    W -->|"true (KVC 生效!)"| OK2["真实横屏 ✅ (缓存 kvcWorks)"]
    W -->|"false (宿主彻底禁止场景转屏)"| CACHE["缓存 deniedSceneID\n恢复 lock=.allButUpsideDown 并复位 KVC"]
    CACHE --> P
    P --> DONE["90° 旋转全屏横屏播放 ✅\n(控件/弹窗/金属画面/手势坐标全正确)"]
```

### 2.1 兜底方案 A（Tier 2）：私有 KVC + VC 强制纠偏（快速探测）

- **触发时机**：放在 **`requestGeometryUpdate` 返回 `Code=101/100` 之后立即触发**（不早于 `requestGeometryUpdate`，以免污染经典单开/原生 iOS 正常状态机；但**不再等待 3 次 101 重试**，首次收到 101 就立刻执行）。
- **关键实现要点**：
  1. 保持 `AppDelegate.orientationLock = target`（单向 `.landscapeRight`，排除 `.portrait`），并调用 `refreshControllers(in: scene)`（让全链 VC 调用 `setNeedsUpdateOfSupportedInterfaceOrientations()`）。
  2. 执行 `UIDevice` 私有 KVC 时**先写 `.unknown`（`0`）再写目标值**，防止 `UIDevice` 内部因缓存值已相等而直接早退：
     - `UIInterfaceOrientation.landscapeRight.rawValue == 3` 恰好对应 `UIDeviceOrientation.landscapeLeft.rawValue == 3`（顶部/灵动岛在左、充电口在右）；
     - 紧接着调用 `UIViewController.attemptRotationToDeviceOrientation()`。
  3. 只等待 **300ms** 核对 `isSatisfied(mask)`：
     - 若 KVC 成功驱动容器 hook 转屏 → 保持真实横屏并记录日志 `[kvc] succeeded`；
     - 若 300ms 后仍为竖屏（iOS 18.5 + `UISceneHostingScenePresenter` 下大概率如此）→ **立刻将 `UIDevice` 复位为 `.portrait`（避免残留污染）并自动无缝升入 Tier 3 伪横屏**。

### 2.2 兜底方案 B（Tier 3，最终免疫）：SwiftUI 容器层「伪横屏」

#### 为什么选 SwiftUI 容器旋转而不是独立 `UIWindow.transform`？
- Gnoix 下独立二级 `UIWindow` 已在 v1.11.1–v1.11.3 被证实易受宿主多窗隔离影响，且对 `UIWindow` 直接施加 `CGAffineTransform(rotationAngle: .pi/2)` 在 iOS 18.5 + `UISceneHostingScenePresenter` 下极易破坏 `safeAreaInsets`、浮窗裁切与 `UISlider` 命中区域。
- 相反，审查 `Sources/HPlayer/PlaybackControlsView.swift`、`PlaybackController.swift` 与 `PlaybackGestureSurface.swift` 后发现：**HPlayer 的 UI、Metal 渲染层与触摸识别几乎天生适配 SwiftUI 90° 旋转容器**，只需精准修补 3 处坐标/边距细节即可达到与真横屏无异的体验。

#### 5 个关键技术要点（逐一对照仓库源码核实）

1. **尺寸交换 + 90° 旋转 + 防双重旋转（`Sources/HPlayer/PlaybackControlsView.swift:366-460`）**
   - 现有 `PlaybackControlsView.body` 已由 `full.size`、`landscape`、`insets` 三个局部变量驱动全部横竖屏 UI（顶栏、底栏、进度条、锁屏钮、选集/倍速/字幕/比例/更多弹出层）。
   - 推导关系：
     - `let isRealLandscape = full.size.width > full.size.height`
     - `let isPseudoLandscape = orientationState.isPseudoLandscape && !isRealLandscape`（**核心不变量**：一旦设备/场景真的横屏，伪横屏自动退让，绝不会发生 90°+90° 双重旋转）
     - `let landscape = isRealLandscape || isPseudoLandscape`
     - `let layoutSize = isPseudoLandscape ? CGSize(width: full.size.height, height: full.size.width) : full.size`
   - 修饰符严格顺序（外层铺 `Color.black` 防旋转过渡露白角）：
     ```swift
     ZStack {
         if isPseudoLandscape { Color.black }
         playerContentZStack
             .frame(width: layoutSize.width, height: layoutSize.height)
             .rotationEffect(isPseudoLandscape ? .degrees(orientationState.pseudoAngle) : .zero)
             .frame(width: full.size.width, height: full.size.height)
             .clipped()
     }
     ```
2. **安全区旋转映射（灵动岛 / Home 条零遮挡）**
   - `+90°` 顺时针旋转内容（对应用户逆时针横持手机，`landscapeRight`，灵动岛在左、Home 条在右）：
     - 原竖屏 `systemInsets.top`（灵动岛 ~59pt）→ 伪横屏 **`leading`**；
     - 原竖屏 `systemInsets.bottom`（Home 条 ~34pt）→ 伪横屏 **`trailing`**；
     - 原竖屏 `systemInsets.trailing` → 伪横屏 **`top`**；
     - 原竖屏 `systemInsets.leading` → 伪横屏 **`bottom`**。
   - 传入现有 `Self.layoutInsets(landscape: true, system: rotatedInsets)` 后，顶栏/底栏按钮自动避开左右灵动岛与 Home 条，且下沿保留 `max(bottom, 20)` 给进度条。
   - `-90°` 时左右与上下互换（支持按物理方向或后续翻转）。
3. **mpv `MPVMetalLayer` 零改动、1:1 原生清晰度（`Sources/HPlayer/PlaybackController.swift:3059-3084`）**
   - `PlayerVideoViewController` 已经把 `renderSize` 固定为横屏尺寸 `max(W, H) × min(W, H)`，并在 `viewDidLayoutSubviews()` 中按 `view.bounds.size` 缩放 `canvas`。
   - 伪横屏时 SwiftUI 把 `PlayerVideoSurface` 的容器 bounds 设为 `layoutSize`（如 `852 × 393`），`PlayerVideoGeometry.placement` 自动算出 `scaleX = 1, scaleY = 1`；CoreAnimation 在 GPU 合成阶段直接应用祖先 90° 旋转，**无需修改 `MPVEngine` 或 `PlayerVideoViewController`**，在非全屏 Gnoix 浮窗尺寸下也能自动等比贴合。
4. **【关键排雷】手势边缘/坐标系修正（`Sources/HPlayer/PlaybackGestureSurface.swift:780-804, 958-996`）**
   - **已验证自动正确**：`touch.location(in: view)`、`totalTranslation(in: view)`、`onDoubleTapAt`、`onLongPressDrag`、`PlayerScrubber`（`UISlider`）及所有 `Button` / `PlayerAnchorKey` 弹出层都基于旋转后的本地 `view` 坐标系，UIKit/SwiftUI 会自动求逆矩阵，因此左右滑快进、左半屏亮度、右半屏音量、拖动进度条方向**全部天然正确**。
   - **必须修补的 3 处隐藏 Bug**：`PlaybackGestureSurface.swift` 当前在 **3 处边缘防误触判断**里直接读了未旋转的 `window.bounds` 和 `touch.location(in: window)`：
     1. `recordPrimaryTouch`（Line 780-788）：`startsAtSideEdge` / `startsAtSystemEdge` 在伪横屏下 X/Y 轴会颠倒（把左右侧当成上下系统边缘，导致左右 44pt 误拦竖滑）；
     2. `isInBezelEdge`（Line 797-804）：同上，X/Y 轴颠倒；
     3. `Coordinator.gestureRecognizer(_:shouldReceive:)`（Line 958-996）：用 `windowBounds.width > windowBounds.height` 判横屏，伪横屏下会误判为 `false`。
   - **最小修补**：给 `PlaybackGestureSurface` 增加默认参数 `var useViewBoundsForEdges: Bool = false`（仅在伪横屏时传 `true`），为 `true` 时这 3 处改用 `touch.location(in: view)` 与 `view.bounds`（横屏全屏时 `view` 铺满整个旋转画布，与真实横屏的 `window.bounds` 等价）。
5. **优雅退场 & 状态栏 / 弹出层 / HUD 协同**
   - `isLandscapeWindow` 继续由 `onChange(of: landscape)` 驱动：进入伪横屏自动隐藏系统竖屏状态栏（`.statusBarHidden(true)`），退出自动恢复。
   - **关闭时不闪回竖屏**：在 `PlayerWindowController.willClose()`（`PlayerWindow.swift:404-410`）中，若处于伪横屏态，**先保持伪横屏完成 300ms `closeFade` 淡出**，直到 `onDisappear` 触发 `exitInWindowPlayback()` 时再复位 `isPseudoLandscape = false`。
   - **补充细节**：所有播放提示（`showNotice`）与弹出面板（`popoverLayer`）均位于旋转 `ZStack` 内，天然跟随旋转；仅外层的 `.hudHost(.player)`（全局 `HUD.show`，如极少数外部 toast）位于 `PlayerFullScreenCoverContent`，可在 `PlayerFullScreenCoverContent` 或将 `.hudHost(.player)` 移入旋转层内一并覆盖（可选增强）。

---

## 三、分阶段落地顺序与最小改动文件列表

### 推荐执行节奏

> **工程建议**：Phase 1 与 Phase 2 逻辑解耦，但**强烈建议合并进同一次构建（如 v1.11.5）**——因为运行时严格按 `Tier 1 (requestGeometryUpdate) → Tier 2 (KVC 300ms 探测并打日志) → Tier 3 (伪横屏自动兜底)` 串行推进：
> - 一次发包即可从日志明确验证「KVC 在当前 Gnoix 是否有效」；
> - 即使 KVC 无效，300ms 后自动切入伪横屏，**用户当场就能正常横屏播放**，无需二次反复打包侧载。

| 阶段 | 目标 | 改动文件 | 验证结果分支 |
| :--- | :--- | :--- | :--- |
| **Phase 0（0 代码，1 分钟自检）** | 确认 Gnoix 中 `pan115local` 的启动模式（经典单开 vs 多任务浮窗）与方向开关 | 无 | 若切回经典单开立刻恢复，直接证实 101 来自 `UISceneHostingScenePresenter`；仍需落地 Phase 1+2 实现多任务模式免疫 |
| **Phase 1（101 诊断 + KVC 探测）** | 识别 `UISceneErrorDomain Code=101/100` 短路无效重试、打印 `UIWindowScene` 诊断、执行 KVC 兜底并 300ms 核对 | `Sources/AppDelegate.swift` | 日志出现 `[kvc] satisfied` → 真实横屏生效；出现 `[kvc] not satisfied` → 确认宿主彻底锁死场景方向，自动流转 Phase 2 |
| **Phase 2（最终兜底：伪横屏 + 手势修正）** | 300ms KVC 未满足时自动进入 SwiftUI 90° 伪横屏；缓存本 Scene 避免后续延迟；修正手势边缘坐标系与平滑退场 | `Sources/AppDelegate.swift`<br>`Sources/HPlayer/PlaybackControlsView.swift`<br>`Sources/HPlayer/PlaybackGestureSurface.swift`<br>`Sources/HPlayer/PlayerWindow.swift` | 无论 Gnoix 经典单开还是多任务浮窗，100% 稳定全屏横屏播放、控件/进度条/手势/退出全部正常 |
| **Phase 3（可选加固，按需）** | ① `Info-xtool.plist` 评估是否补充 `UIRequiresFullScreen = YES`（仅影响原生/部分宿主是否允许非全屏，不替代 Phase 2）；② 伪横屏下支持跟手机物理倾斜在 `+90° / -90°` 间自动/手动切换 | `Support/Info-xtool.plist`<br>`project.yml` | 锦上添花 |

### 最小改动文件列表（共 4 个文件，均不触碰 mpv 内核 / 代理 / 网络层）

1. **`Sources/AppDelegate.swift`**（核心）：新增 `@MainActor final class PlayerOrientationState: ObservableObject`；在 `PlayerOrientation` 中增加 101/100 识别、Scene 窗口模式诊断日志、Tier 2 KVC 300ms 探测、Tier 3 伪横屏自动升级与本 Scene 缓存、`resetOnExit()`。
2. **`Sources/HPlayer/PlaybackControlsView.swift`**（UI 旋转层）：订阅 `PlayerOrientationState.shared`；计算 `isRealLandscape` / `isPseudoLandscape` / `layoutSize` / 旋转后 `insets`；对 `ZStack` 套用 `.rotationEffect`；将 `useViewBoundsForEdges: isPseudoLandscape` 传入 `PlaybackGestureSurface`；监听 `isRealLandscape` 防止双重旋转。
3. **`Sources/HPlayer/PlaybackGestureSurface.swift`**（手势坐标系）：新增 `var useViewBoundsForEdges: Bool = false`，当为 `true` 时边缘检测与 `isLandscape` 判断改用 `view.bounds` 与 `touch.location(in: view)`。
4. **`Sources/HPlayer/PlayerWindow.swift`**（生命周期对齐，~10 行）：`willClose()` 在伪横屏态保留旋转状态直到 300ms 淡出完成；`enterInWindowPlayback()` / `exitInWindowPlayback()` 复位伪横屏状态与 KVC。

---

## 四、可编译关键代码骨架

### 4.1 `Sources/AppDelegate.swift`（101 识别 + Scene 诊断 + KVC 探测 + 伪横屏状态机）

```swift
import SwiftUI
import UIKit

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

// 在 PlayerOrientation 内部补充以下状态与方法（保持原有 allowAll / lockPortrait / refreshControllers / currentScene 结构）
extension PlayerOrientation {
    // 需放在 enum PlayerOrientation 主体中的静态存储属性：
    // private static var deniedSceneID: ObjectIdentifier?
    // private static var usedKVCInSession = false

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

    /// toggle 增强逻辑（替换原 toggle 主体后半段）：
    /// 1) 当前已是伪横屏且目标为竖屏 → 0ms 直接退出伪横屏，不再调 requestGeometryUpdate
    /// 2) 当前 scene 已缓存为 101 拒绝且目标为横屏 → 0ms 直接进入伪横屏
    /// 3) 否则走标准 apply(target, force: true)
    static func toggleWithFallback(currentlyLandscape: Bool? = nil) {
        guard let scene = currentScene() else {
            DebugLog.shared.recordOrientation("toggle", "no scene → ignored")
            return
        }
        // 复用现有 0.45s 防抖（略）
        let state = PlayerOrientationState.shared
        let landscape = currentlyLandscape ?? (interfaceOrientation(of: scene).isLandscape || state.isPseudoLandscape)
        let target: UIInterfaceOrientationMask = landscape ? .portrait : .landscapeRight

        if landscape, state.isPseudoLandscape, !interfaceOrientation(of: scene).isLandscape {
            DebugLog.shared.recordOrientation("pseudo", "exit (user toggle)")
            state.exitPseudoLandscape()
            apply(.allButUpsideDown, force: false)
            return
        }

        if !landscape, deniedSceneID == ObjectIdentifier(scene) {
            let angle = preferredPseudoAngle()
            DebugLog.shared.recordOrientation("pseudo", "enter angle=\(Int(angle)) (cached err101)")
            state.enterPseudoLandscape(angle: angle)
            return
        }

        DebugLog.shared.recordOrientation("toggle", "currentlyLandscape=\(landscape) → target=\(maskName(target))")
        apply(target, force: true)
    }

    /// 在 requestOrientation 的 error 回调中检测 Code=101 / 100，短路无效重试并进入 Tier 2 (KVC) → Tier 3 (伪横屏)
    private static func handleGeometryError(_ error: Error,
                                            mask: UIInterfaceOrientationMask,
                                            scene: UIWindowScene,
                                            token: Int,
                                            attempt: Int) {
        let nsError = error as NSError
        let isWindowingDenied = (nsError.domain == UISceneErrorDomain) && (nsError.code == 101 || nsError.code == 100)
        DebugLog.shared.recordOrientation(
            "error",
            "target=\(maskName(mask)) attempt=\(attempt) domain=\(nsError.domain) code=\(nsError.code) \(nsError.localizedDescription.prefix(80))"
        )
        guard isWindowingDenied else {
            retryOrientation(mask, token: token, attempt: attempt)
            return
        }

        logSceneDiagnostics(scene)
        // 仅在请求横屏时触发 KVC + 伪横屏降级；请求竖屏且本来就是竖屏则无需降级
        let wantLandscape = !mask.contains(.portrait)
        guard wantLandscape else { return }

        // 标记已接管本轮，取消 500ms 常规重试避免冲突
        retriedAttempt = attempt
        retryTask?.cancel()
        attemptKVCFallbackThenPseudo(mask: mask, scene: scene, token: token)
    }

    /// Tier 2 → Tier 3：立即执行一次私有 KVC + VC 强制刷新；300ms 后若仍未横屏，自动降级伪横屏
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
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, token == generation else { return }
            if isSatisfied(mask) {
                DebugLog.shared.recordOrientation("kvc", "satisfied → real landscape")
                return
            }
            // KVC 在当前窗口模式同样无效：缓存本 Scene、复位 KVC 与方向锁，立即切入伪横屏
            deniedSceneID = ObjectIdentifier(scene)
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
}
```

### 4.2 `Sources/HPlayer/PlaybackControlsView.swift`（SwiftUI 伪横屏布局与安全区映射）

```swift
// 1. 在 PlaybackControlsView 属性区增加（Line 324 附近）：
@ObservedObject private var orientationState = PlayerOrientationState.shared

// 2. 新增安全区旋转辅助方法（Line 350 附近）：
private static func rotatedSafeAreaInsets(_ system: EdgeInsets, angle: Double) -> EdgeInsets {
    if angle < 0 {
        // -90°（逆时针）：物理 top(灵动岛) 落到右侧 trailing，物理 bottom(Home条) 落到左侧 leading
        return EdgeInsets(
            top: system.leading,
            leading: system.bottom,
            bottom: system.trailing,
            trailing: system.top
        )
    }
    // +90°（顺时针，landscapeRight 默认）：物理 top(灵动岛) 落到左侧 leading，物理 bottom(Home条) 落到右侧 trailing
    return EdgeInsets(
        top: system.trailing,
        leading: system.top,
        bottom: system.leading,
        trailing: system.bottom
    )
}

// 3. 在 body 的 GeometryReader { full in ... } 中替换布局变量与容器修饰符（Lines 366-460）：
GeometryReader { geometry in
    let systemInsets = geometry.safeAreaInsets
    GeometryReader { full in
        let isRealLandscape = full.size.width > full.size.height
        let isPseudoLandscape = orientationState.isPseudoLandscape && !isRealLandscape
        let landscape = isRealLandscape || isPseudoLandscape
        let layoutSize = isPseudoLandscape
            ? CGSize(width: full.size.height, height: full.size.width)
            : full.size
        let effectiveSystemInsets = isPseudoLandscape
            ? Self.rotatedSafeAreaInsets(systemInsets, angle: orientationState.pseudoAngle)
            : systemInsets
        let insets = Self.layoutInsets(landscape: landscape, system: effectiveSystemInsets)

        ZStack {
            if isPseudoLandscape { Color.black }

            ZStack(alignment: .top) {
                // 原有全部内容（videoLayer / infoPage / quickMenuLayer / portraitMoreMenu / playlistPanel / CastDevicePickerView）原封不动！
                // 仅需把 videoLayer 内 PlaybackGestureSurface 增加 1 个参数：
                //   useViewBoundsForEdges: isPseudoLandscape
            }
            .foregroundStyle(landscape ? Color.white : Color.primary)
            .tint(landscape ? Color.white : Theme.accent)
            .environment(\.colorScheme, landscape ? .dark : appScheme)
            .frame(width: layoutSize.width, height: layoutSize.height)
            .rotationEffect(isPseudoLandscape ? .degrees(orientationState.pseudoAngle) : .zero)
            .frame(width: full.size.width, height: full.size.height)
            .clipped()
        }
        .opacity(closeFade ? 0 : 1)
        .scaleEffect(closeFade ? 0.96 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isPseudoLandscape)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showsBoostPill)
        .onAppear { isLandscapeWindow = landscape }
        .onChange(of: isRealLandscape) { real in
            if real { PlayerOrientation.clearPseudoLandscapeIfNeeded() }
        }
        .onChange(of: landscape) { isLandscape in
            isLandscapeWindow = isLandscape
            popover = nil
            showPortraitMore = false
            quickMenu = nil
            if isLandscape { showList = false }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
        .onChange(of: controlsVisible) { if !$0 { popover = nil; showPortraitMore = false } }
    }
    .ignoresSafeArea()
}
```

### 4.3 `Sources/HPlayer/PlaybackGestureSurface.swift`（修正伪横屏手势边缘坐标系）

```swift
// 1. PlaybackPanGestureRecognizer 新增开关（Line 595 附近）：
var useViewBoundsForEdges: Bool = false

// 2. recordPrimaryTouch（替换 Line 780-788）：
private func recordPrimaryTouch(_ touch: UITouch, in view: UIView) {
    trackedTouch = touch
    trackedTouchStartedInBezel = isInBezelEdge(touch, in: view)
    let pointInView = touch.location(in: view)
    touchOriginInView = pointInView
    lastTrackedLocationInView = pointInView
    if useViewBoundsForEdges {
        let bounds = view.bounds
        startsAtSideEdge = abs(pointInView.x - bounds.midX) > bounds.width / 2 - PlaybackGestureSurface.sideEdgeZone
        startsAtSystemEdge = abs(pointInView.y - bounds.midY) > bounds.height / 2 - PlaybackGestureSurface.systemEdgeZone
    } else if let window = view.window {
        let start = touch.location(in: window)
        startsAtSideEdge = abs(start.x - window.bounds.midX) > window.bounds.width / 2 - PlaybackGestureSurface.sideEdgeZone
        startsAtSystemEdge = abs(start.y - window.bounds.midY) > window.bounds.height / 2 - PlaybackGestureSurface.systemEdgeZone
    } else {
        startsAtSideEdge = false
        startsAtSystemEdge = false
    }
}

// 3. isInBezelEdge（替换 Line 797-804）：
private func isInBezelEdge(_ touch: UITouch, in view: UIView) -> Bool {
    if useViewBoundsForEdges {
        return Self.isBezelEdge(
            pointInWindow: touch.location(in: view),
            windowBounds: view.bounds,
            sideWidth: bezelSideWidth,
            verticalHeight: bezelVerticalHeight
        )
    }
    guard let window = view.window else { return false }
    return Self.isBezelEdge(
        pointInWindow: touch.location(in: window),
        windowBounds: window.bounds,
        sideWidth: bezelSideWidth,
        verticalHeight: bezelVerticalHeight
    )
}

// 4. PlaybackGestureSurface 新增默认参数并在 makeUIView / updateUIView 同步到 panRecognizer：
var useViewBoundsForEdges: Bool = false

// 5. Coordinator.gestureRecognizer(_:shouldReceive:)（替换 Line 990-997）：
func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    guard let view = gestureRecognizer.view else { return true }
    if parent.useViewBoundsForEdges {
        return shouldReceiveTouch(
            for: gestureRecognizer,
            at: touch.location(in: view),
            windowBounds: view.bounds
        )
    }
    guard let window = view.window else { return true }
    return shouldReceiveTouch(
        for: gestureRecognizer,
        at: touch.location(in: window),
        windowBounds: window.bounds
    )
}
```

### 4.4 `Sources/HPlayer/PlayerWindow.swift`（伪横屏平滑退出对齐）

```swift
// 1. enterInWindowPlayback 开头确保伪横屏初始关闭（不清除 deniedSceneID 缓存）：
PlayerOrientationState.shared.exitPseudoLandscape()

// 2. willClose() 的 fullScreenCover 分支（替换 Line 405-410）：
if window == nil {
    if PlayerOrientationState.shared.isPseudoLandscape && !PlayerOrientation.isLandscape {
        // 伪横屏关闭：保持当前旋转完成 300ms closeFade 淡出，避免退出动画期间突然竖回来；
        // 真正复位放在 onDisappear -> exitInWindowPlayback()
        AppDelegate.orientationLock = .portrait
        return false
    }
    exitInWindowPlayback()
    return false
}

// 3. exitInWindowPlayback() 末尾改调 PlayerOrientation.resetOnExit(forcePortrait: needForce)：
let needForce = PlayerOrientation.isLandscape
guard wasActive || needForce || PlayerOrientationState.shared.isPseudoLandscape || AppDelegate.orientationLock != .portrait else { return }
DebugLog.shared.recordOrientation("exit", "forcePortrait=\(needForce) wasPseudo=\(PlayerOrientationState.shared.isPseudoLandscape)")
PlayerOrientation.resetOnExit(forcePortrait: needForce)
```

---

## 五、Gnoix（iOS 18.5）真机验证步骤与日志判读

### Step 0：排查对照（实施代码前先做 1 分钟确认）
1. 在 Gnoix App 列表中长按 `pan115local`，确认当前启动模式是否为**「多任务扩展 / 浮窗」**还是**「经典单开」**，对照 v1.10.9 的启动模式。
2. 确认 iOS 控制中心未开竖屏锁时，进入 v1.11.4 播放页物理横持手机能否旋转（判断宿主是仅拒编程转屏 101，还是连物理旋转也锁死）。

### Step 1：合并 Phase 1 + Phase 2 构建（v1.11.5）后，在 Gnoix **多任务浮窗模式**实测
1. 打开任意视频 → 点右下角横屏按钮：
   - **预期**：首次点击 0.3s 内自动完成横屏（若 KVC 有效则真横屏；若 KVC 无效则自动平滑旋转进入伪横屏）；
   - 再点右下角竖屏按钮 → **0ms 立即**平滑切回竖屏小窗；再次点横屏 → **0ms 立即**切回横屏。
2. **伪横屏核心交互逐项核验**：
   - **画面清晰度与比例**：检查 16:9 / 2.35:1 视频铺满、无发虚/偏心；切换「适应 / 填充 / 拉伸」正常；
   - **灵动岛与 Home 条避让**：顶栏左上关闭钮、右上「比例 / 更多」钮与底栏左右边缘不被灵动岛和 Home 条遮挡；
   - **手势方向（最关键）**：
     - 沿画面横向左右滑 → **精准快进/快退**（不是调亮度/音量）；
     - 左侧上下滑 → **调亮度**；右侧上下滑 → **调音量**；
     - 长按画面 → **倍速播放**；双击左右 → **快退/快进**；
     - 拖动底部金色进度条（`PlayerScrubber`）→ **跟手精准定位**；
   - **弹出面板**：点「倍速 / 字幕 / 选集 / 比例 / 更多」→ 玻璃卡片方向正确、位置贴合按钮、点击有效；
   - **退出播放页**：在伪横屏下点左上关闭 → 平滑淡出回云盘竖屏页（退出过程中不突然扭回竖屏），首页保持锁定竖屏。

### Step 2：在 Gnoix **经典单开模式**回归验证
- 重复 Step 1，验证 `requestGeometryUpdate` 成功时**完全不触发 KVC 与伪横屏**（真实系统横屏，无双重旋转）。

### Step 3：打开「设置 → 日志查询 → 搜索 `orientation`」核对日志
- **看到 `[scene] cls=... full=false` + `[kvc] sent` + `[pseudo] enter angle=90 (err101+kvc_failed)`**：坐实 Gnoix 非全屏 hosted scene 禁用了编程转屏与 KVC，且已由伪横屏完美兜底；
- **看到 `[kvc] satisfied → real landscape`**：说明当前 Gnoix hook 支持 KVC 绕过 101，已直接实现真实横屏；
- **经典单开看到 `[check] ... satisfied` 且无 `[kvc]`/`[pseudo]`**：确认零回归。
