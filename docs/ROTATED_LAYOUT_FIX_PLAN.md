# v1.11.7 纯 UIKit 容器旋转下「UI 横屏但视频未旋转 / 只占局部」根因诊断与最小修复方案

> **分析基线**：`/home/ubuntu/work/pan115-opt`，当前 `HEAD = f4abf7b`（`v1.11.7`）  
> **故障现场**：Gnoix 多任务浮窗模式（`UISceneErrorDomain Code=101` 禁止 `requestGeometryUpdate`）触发 `PlayerRotatableContainerViewController` 纯 UIKit 容器旋转后，用户截图显示：**整个播放页 UI（标题、文件信息、底部操作栏/按钮）已横屏旋转，但视频画面本身仍为竖屏方向 / 未跟着旋转或仅占局部**（用户原话：「底部的操作栏变成横着的了 视频没变」）。  
> **硬性约束**：
> 1. 只写本诊断与修复方案文档，不修改任何源码；
> 2. **绝不回退** `v1.11.5` 的 SwiftUI `.rotationEffect(...)`；
> 3. **零新增非弱（`weak=0`）`SwiftUICore` / iOS 27 SDK 符号**（本机 Ubuntu `xtool` 链接 `iPhoneOS27.1.sdk` 运行于真机 iOS 18.5，严禁引入仓库尚未绑定的 SwiftUI API 如 `UIHostingController.safeAreaRegions`、`SafeAreaRegions` 等）。

---

## 一、核心结论（先看结论再看取证）

**为什么真实系统横屏完全正常，而 v1.11.7 的 UIKit 容器旋转出现「UI 旋转、视频没跟着转 / 缩在局部」？**

根因不是单一处失误，而是 **UIKit↔SwiftUI 宿主桥接层、SwiftUI 布局切换层、视频控制器几何层** 三处缺陷在 `CGAffineTransform` 模拟旋转路径上叠加爆发：

1. **【主因 #1 — `PlayerWindow.swift:1022-1084`】把 `CGAffineTransform(rotationAngle: ±π/2)` 直接施加在 `UIHostingController.view`（`_UIHostingView`）本身**：
   - `_UIHostingView` 不是普通 `UIView`，它是 SwiftUI `ViewGraph`、安全区回推、以及内部 `UIViewControllerRepresentable`（`PlayerVideoSurface` → `PlayerVideoViewController`）的桥接根视图。
   - 直接旋转 `_UIHostingView` 后，其 **`frame` 仍为竖屏 `W×H`，而 `bounds` 为横屏 `H×W`**（`frame ≠ bounds`）；同时 `setPseudoAngle`（`L1049-1059`）把 `transform` + `bounds` + `center` + `hostingController.view.layoutIfNeeded()` 全部塞进同一个 `UIView.animate(0.25s)` 事务，并且外层 `PlayerFullScreenCoverContent`（`L1145-1161`）监听了整个 `orientationState`，在旋转瞬间连续 3–4 次重设 `hostingController.rootView = AnyView(...)`。
   - 这直接破坏了 `_UIHostingView` 内部 `GeometryReader` 安全区反推与子 `UIViewControllerRepresentable`（`PlayerVideoViewController`）的尺寸/变换同步。
2. **【主因 #2 — `PlaybackControlsView.swift:369-396, 1783`】`landscape` 与 `PlayerVideoSurface` 尺寸完全被动依赖 `GeometryReader`，无伪横屏显式不变量与尺寸透传**：
   - `let landscape = full.size.width > full.size.height`（`L374`）完全未联动 `orientationState.isPseudoLandscape`；一旦 `_UIHostingView` 在直接旋转下把 `frame`（`W×H`）或错位安全区喂给外/内两层 `GeometryReader`，`landscape` 会卡死在 `false`——**整个竖屏页（顶部 221pt 小窗视频 + 下方 `infoPage`「标题、文件信息、快捷按钮」）被整体旋转 90°，视频缩在边上只占一小条**。
   - 即便 `full.size` 切到了 `H×W`（`landscape == true`，底部操作栏变成横着的），`PlayerVideoSurface(playback: playback)`（`L1783`）既没有显式 `.frame(width:height:)` 约束，也没有传入 `containerSize` / `pseudoAngle`，完全被动等待 SwiftUI 的 `PlatformViewControllerHost` 在旋转后的 `_UIHostingView` 里回调 `viewDidLayoutSubviews()`。
3. **【主因 #3 — `PlaybackController.swift:2971-2974, 3028-3085`】`PlayerVideoViewController` 在伪横屏下既不触发 `viewWillTransition`，又不响应 `updateUIViewController`，且 `renderSize` 写死取物理屏 `screen.bounds`**：
   - 真实系统横屏时，UIKit 会主动回调 `PlayerVideoViewController.viewWillTransition(to:with:)`（`L3042-3056`），在 `alongsideTransition` 和 `completion` 中两度强制执行 `applyGeometry(in:)`；且真实横屏下整条链路上 **`hostingController.view.transform == .identity`、`canvas.transform == Scale(1,1) == .identity`**。
   - UIKit 容器旋转时：**① `viewWillTransition` 永不触发**；**② `updateUIViewController`（`L2971-2974`）调用的 `setVideo(aspect:stretch:)` 在 `L3029` 因 `aspect/stretch` 未变直接早退**，从不重算 `applyGeometry`；**③ `renderSize`（`L3063-3066`）取 `view.window?.screen.bounds.size`（物理全屏 `393×852`）而非 Gnoix 浮窗实际 `view.window?.bounds.size`**，导致浮窗横屏下 `canvas.bounds` 远大于容器，必须再叠加一层非单位 `canvas.transform = scale(sx, sy)`；若 `view.bounds.size` 仍滞留在竖屏小窗尺寸（`393×221`），`canvas` 就会继续保持 `scale ≈ 0.56`、被 `container.clipsToBounds = true` 裁切在局部。
4. **【关于 `MPVMetalLayer` / `CAMetalLayer` 与 `mpv video-rotate` 的关键澄清】**：
   - `PlayerCanvasView`（`layerClass = MPVMetalLayer`）在竖屏模式下**原本就对 `canvas` 施加了 `canvas.transform = CGAffineTransform(scaleX: 0.56, y: 0.56)` 且能在 Gnoix 正常显示**，说明 `MPVMetalLayer` 并非完全不支持 CoreAnimation `transform`。
   - **不能**用「保持图层不转、让 `mpv` 设置 `video-rotate=90`」替代容器旋转：`MPVKit` iOS 渲染上下文在初始化后不会响应图层尺寸变化（`PlaybackController.swift:2997`），`canvas.bounds` 固定为横屏 `852×393`；若在横屏纹理内把画面转 90°，16:9 视频会被压成 `221×393`（分辨率直降 2.17 倍发虚），且 ASS/SRT 字幕仍横向渲染导致字画垂直错位。
   - **次级风险（Plan B 逃生舱）**：若在修复主因 #1–#3 后，真机诊断日志显示 Gnoix 多任务 `UISceneHostingScenePresenter`（跨进程 `CALayerHost`）仍对「嵌套在 `UIHostingController` / `UIViewControllerRepresentable` 内部的 `CAMetalLayer`」存在旋转合成缺陷，可直接启用 **Plan B**：将 `PlayerVideoViewController` 提升为 `PlayerRotatableContainerViewController` 的底层纯 UIKit 兄弟视图，在 `canvas` 自身直接施加组合矩阵 `CGAffineTransform(rotationAngle: ±π/2).scaledBy(x: sx, y: sy)`，而仅让上层透明 SwiftUI 控制页走 `rotationStageView` 旋转。

---

## 二、真实系统横屏 vs v1.11.7 UIKit 容器旋转：逐层架构与坐标对比

### 2.1 视图与图层层级对照

```mermaid
flowchart TB
    subgraph REAL["✅ 真实系统横屏（原生 iOS / Gnoix 经典单开）"]
        direction TB
        RW["UIWindow\nbounds = 852×393, transform = identity\n(WindowServer 硬件扫描输出旋转 90°)"]
        RC["PlayerRotatableContainerViewController.view\nbounds = 852×393, transform = identity"]
        RH["hostingController.view (_UIHostingView)\nframe = bounds = 852×393, transform = identity"]
        RG["PlaybackControlsView\nGeometryReader full.size = 852×393\nlandscape = true (infoPage 卸载)"]
        RV["PlayerVideoViewController.view\nviewWillTransition(852×393) 触发\nbounds = 852×393, transform = identity"]
        RM["canvas (PlayerCanvasView / MPVMetalLayer)\nbounds = 852×393, center = (426, 196.5)\ncanvas.transform = Scale(1, 1) = identity\nMoltenVK drawableSize = 2556×1179"]
        RW --> RC --> RH --> RG --> RV --> RM
    end

    subgraph BROKEN["❌ v1.11.7 UIKit 容器旋转（Gnoix 多任务浮窗 Code=101）"]
        direction TB
        BW["UIWindow (Gnoix UISceneHosting / CALayerHost)\nbounds = W×H (如 393×852 或浮窗 360×620)\ntransform = identity (WindowServer 不旋转)"]
        BC["PlayerRotatableContainerViewController.view\nbounds = W×H, transform = identity"]
        BH["❌ hostingController.view (_UIHostingView)\n直接挂 transform = Rot(±π/2)!\nbounds = H×W, 但 frame = W×H (竖屏!)\n安全区/rootView 重赋/动画内 layoutIfNeeded 竞态"]
        BG["❌ PlaybackControlsView\nGeometryReader 受 _UIHostingView 旋转+安全区干扰\nlandscape 仅看 full.size；未把目标尺寸传给视频层"]
        BV["❌ PlayerVideoViewController.view\nviewWillTransition 永不触发!\nupdateUIViewController 早退跳过 applyGeometry!\nbounds 滞留竖屏小窗 W×221 或与宿主失步"]
        BM["❌ canvas (PlayerCanvasView / MPVMetalLayer)\nrenderSize 写死 screen.bounds (852×393) 非浮窗尺寸\ncanvas.transform = Scale(0.56) 叠加祖先 Rot(±π/2)\n结果：UI 旋转但视频缩在局部 / 方向尺寸错位"]
        BW --> BC --> BH --> BG --> BV --> BM
    end
```

### 2.2 逐层精确对照表（含代码行号）

| 层级 | 代码位置 | 真实系统横屏 | v1.11.7 UIKit 容器旋转 | 故障机制 |
| :--- | :--- | :--- | :--- | :--- |
| **1. 窗口 / Scene** | `PlayerWindow.swift` / Gnoix 宿主 | `window.bounds = (852, 393)`，硬件合成整窗横屏 | `window.bounds = (W, H)`（竖屏全屏或更小浮窗），`CALayerHost` 远程呈像 | 系统不旋转，且 `window.bounds` 可能小于 `screen.bounds` |
| **2. 容器 VC** | `PlayerWindow.swift:1007-1085` | `isPseudo = false`，`hostingController.view` 为 `identity`、`bounds == frame == (852, 393)` | **直接**对 `hostingController.view` 设置 `transform = Rot(±π/2)`、`bounds = (H, W)`、`center = (W/2, H/2)` | **缺陷 1**：`_UIHostingView` 自身带非单位 `transform`，`frame (W×H) ≠ bounds (H×W)` |
| **3. 动画与重赋竞态** | `PlayerWindow.swift:1049-1061, 1145-1161` | 系统 `TransitionCoordinator` 统一驱动所有子 VC | `UIView.animate(0.25)` 内同步改 `transform`+`bounds`+`layoutIfNeeded()`；同时 `PlayerFullScreenCoverContent` 因监听 `orientationState` 反复执行 `hostingController.rootView = AnyView(...)` | **缺陷 2**：SwiftUI 尚未提交布局，动画事务已锁定旧子视图尺寸，且 `rootView` 被连续重建覆写 |
| **4. SwiftUI 根布局** | `PlaybackControlsView.swift:369-396` | `full.size = (852, 393)` → `landscape = true`，`infoPage` 卸载，`videoLayer` 占满 `852×393` | 双层 `GeometryReader` 受旋转后的 `_UIHostingView` 安全区影响；`landscape` 仅判断 `full.size.width > full.size.height` | **缺陷 3**：若 `full.size` 读到旋转前/frame 尺寸，`landscape` 保持 `false`（整页含标题、文件信息、小窗被横转）；即便为 `true`，视频层未收到显式尺寸 |
| **5. 视频层 Representable** | `PlaybackControlsView.swift:1783`<br>`PlaybackController.swift:2954-2975` | `PlayerVideoSurface` 占满 `videoLayer`；旋转由 `viewWillTransition` 接管 | `PlayerVideoSurface(playback:)` 不接收 `containerSize`；`updateUIViewController` 调 `setVideo(aspect:stretch:)` 在 `L3029` 因比例未变直接 `return` | **缺陷 4**：伪横屏下**既无 `viewWillTransition` 也无 `updateUIViewController` 几何更新** |
| **6. 视频 VC 几何计算** | `PlaybackController.swift:3036-3085`<br>`PlayerVideoGeometry.swift:59-74` | `renderSize = (852, 393)`，`container = (852, 393)` → `scale = 1.0` → `canvas.transform = identity` | `renderSize` 用 `screen.bounds`（`852×393`）忽略浮窗尺寸；若 `container` 滞留 `393×221` 或 `393×852`，`placement` 算出 `scale = 0.5625`、`center = (196.5, 110.5)` | **缺陷 5**：视频被按竖屏小窗比例缩放在局部并被 `clipsToBounds` 裁切，且在浮窗下产生非 1:1 二次缩放 |
| **7. Metal 渲染层** | `PlaybackController.swift:548, 2997, 3088-3133`<br>`MPVEngine.swift:89` | `MPVMetalLayer` 固定 `bounds = 852×393`、`drawableSize = 2556×1179`、`video-rotate = no`，祖先与自身均 `identity` | `MPVMetalLayer` 位于旋转的 `_UIHostingView` → SwiftUI `PlatformViewControllerHost` → `PlayerVideoViewController.view` 之下，叠加 `canvas.transform` | **缺陷 6（潜在次级风险）**：跨 `UIHostingController` + `UIViewControllerRepresentable` + `CALayerHost` 嵌套变换存在合成失真风险 |

---

## 三、精确根因定位（逐行代码取证）

### 根因 1：`PlayerRotatableContainerViewController` 直接变换 `_UIHostingView` 且触发 `rootView` 重赋风暴

**代码位置**：
- [PlayerWindow.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlayerWindow.swift#L1022-L1031)（`viewDidLoad` 直接挂接 `hostingController.view`）
- [PlayerWindow.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlayerWindow.swift#L1042-L1061)（`setPseudoAngle` 在动画块内同步 `layoutIfNeeded`）
- [PlayerWindow.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlayerWindow.swift#L1076-L1084)（`layoutHostedView` 直接改 `hostingController.view.transform`）
- [PlayerWindow.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlayerWindow.swift#L1141-L1174)（`PlayerFullScreenCoverContent` 观察 `orientationState` 引发反复 `updateUIViewController`）

**具体问题**：
1. **`_UIHostingView` 禁止直接挂非单位 `transform`**：
   ```swift
   // PlayerWindow.swift:1078-1080（问题代码）
   hostingController.view.transform = isPseudo ? CGAffineTransform(rotationAngle: pseudoAngle) : .identity
   hostingController.view.bounds = CGRect(origin: .zero, size: targetSize)
   hostingController.view.center = CGPoint(x: size.width / 2, y: size.height / 2)
   ```
   当 `size = (393, 852)`、`pseudoAngle = +π/2` 时：
   - `hostingController.view.bounds` 为 `(0, 0, 852, 393)`（横屏），但 `hostingController.view.frame` 为 `(0, 0, 393, 852)`（竖屏）！
   - iOS 16–18 的 `_UIHostingView` 在安全区计算（`_updateSafeAreaInsets`）、子 `UIViewControllerRepresentable`（`PlatformViewControllerHost`）坐标系换算、布局边距传播中均隐含假设宿主自身 `transform == .identity`（`frame.size == bounds.size`）。直接旋转 `_UIHostingView` 会导致安全区回推错乱与子 `UIViewControllerRepresentable` 布局脱节。
2. **`UIView.animate` 与 SwiftUI 异步事务错拍**：
   - `setPseudoAngle` 在 `UIView.animate(withDuration: 0.25)` 中改完 `transform` 与 `bounds` 后立刻调用 `hostingController.view.layoutIfNeeded()`，此时 `publishRotatedSafeAreaIfNeeded()` 还没跑（在 `L1061` 才异步 `DispatchQueue.main.async` 写入 `pseudoSafeAreaInsets`），而 SwiftUI 内部状态切换（`landscape: false → true`、`isFullscreenChrome: false → true`）又在下一帧回写，导致子 `PlayerVideoViewController` 的布局落在错误中间态。
3. **`PlayerFullScreenCoverContent` 反复覆写 `hostingController.rootView`**：
   - `PlayerFullScreenCoverContent`（`L1145`）直接持有 `@ObservedObject private var orientationState = PlayerOrientationState.shared`。每次 `pseudoAngle`、`pseudoSafeAreaInsets`、`isFullscreenChrome` 甚至点屏切换控制栏引发 `hidesSystemOverlays` 变化，都会重建 `PlayerRotatableContainer(rootView: AnyView(...))` 并调用 `hostingController.rootView = rootView`（`L1040`），在旋转动画期间不断冲刷 SwiftUI 根视图树。

---

### 根因 2：`PlaybackControlsView` 双层 `GeometryReader` 仅凭 `full.size` 判方向，且未约束/通知 `PlayerVideoSurface`

**代码位置**：
- [PlaybackControlsView.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackControlsView.swift#L369-L396)（双层 `GeometryReader`、`landscape` 判定、`VStack` 布局）
- [PlaybackControlsView.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackControlsView.swift#L1771-L1884)（`videoLayer` 内嵌入 `PlayerVideoSurface`）

**具体问题**：
1. **解释两种完全符合用户反馈截图的现象**：
   - **分支 A（`full.size` 未跟随交换，仍为竖屏 `W×H`）**：`landscape = full.size.width > full.size.height` 为 `false`。此时 `VStack` 仍渲染竖屏结构——顶部 221pt `videoLayer` + 下方 `infoPage`（**标题、文件信息、快捷按钮**），然后被外层 `hostingController.view.transform = ±π/2` 整体横转 90°。用户在截图里看到标题、文件信息、按钮全都横过来了，而视频只是顶边（转后变侧边）窄窄的一小块（`221×393`）。
   - **分支 B（`full.size` 已变成 `H×W`，`landscape = true`）**：控制栏切换成横屏 `topBar`（标题/画质标签/按钮）+ `bottomBar`（横排进度条与按钮，「底部的操作栏变成横着的了」），但 `PlayerVideoSurface`（`L1783`）既没有显式 `.frame(width: layoutSize.width, height: ...)`，也没有收到 `containerSize` 变更通知，底层的 `PlayerVideoViewController` 仍停留在竖屏小窗的 `bounds` / `scale` 上（「视频没变 / 只占一部分」）。
2. **两处缺口**：
   - `L374` 未将 `orientationState.isPseudoLandscape` 纳入 `landscape` / `layoutSize` 兜底不变量；
   - `L1783` `PlayerVideoSurface(playback: playback)` 缺失目标容器尺寸参数，导致 SwiftUI 无法在旋转切换时强制同步 `PlayerVideoViewController`。

---

### 根因 3：`PlayerVideoViewController` 在模拟旋转下几何更新链路断裂 + `renderSize` 忽略 Gnoix 浮窗尺寸

**代码位置**：
- [PlaybackController.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackController.swift#L2954-L2975)（`PlayerVideoSurface`）
- [PlaybackController.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackController.swift#L3028-L3086)（`setVideo`、`viewDidLayoutSubviews`、`viewWillTransition`、`applyGeometry`）
- [PlayerVideoGeometry.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlayerVideoGeometry.swift#L59-L74)（`placement` 缩放算法）

**具体问题**：
1. **`viewWillTransition` 缺失 + `updateUIViewController` 早退**：
   - 真实系统旋转通过 `viewWillTransition(to:with:)`（`L3042`）主动推送目标容器尺寸并驱动 `applyGeometry`。
   - UIKit 容器旋转不触发 `viewWillTransition`；而 `updateUIViewController`（`L2971-2974`）只调 `controller.setVideo(aspect:stretch:)`，`setVideo` 首行即 `guard aspect != videoAspect || stretch != self.stretch else { return }`（`L3029`）——**视频宽高比在横竖屏切换时根本没变，所以 `updateUIViewController` 100% 早退、永不调用 `applyGeometry`！**
2. **一旦 `view.bounds.size` 滞留在竖屏尺寸，`placement` 会把视频锁死在 0.56× 局部**：
   - 以 iPhone `393×852`、16:9 视频为例：`renderSize = (852, 393)`，`pictureSize = (698.67, 393)`。
   - 若 `container` 仍停留在竖屏小窗 `(393, 221)`（或未同步更新）：`scale = 393 / 698.67 = 0.5625`，`canvas.center = (196.5, 110.5)`，并被 `container.clipsToBounds = true`（`L3014`）裁切在 `(0, 0, 393, 221)` 局部区域内。
3. **`renderSize` 写死取 `view.window?.screen.bounds.size`（物理全屏）而非 `view.window?.bounds.size`（浮窗尺寸）**：
   - `L3063-3066`：
     ```swift
     let screen = view.window?.screen.bounds.size ?? UIScreen.main.bounds.size
     let reference = screen.width > 0 && screen.height > 0 ? screen : container
     renderSize = CGSize(width: max(reference.width, reference.height), height: min(reference.width, reference.height))
     ```
   - 在 Gnoix 多任务浮窗中，`window.bounds` 可能是如 `360×640` 的浮窗，而 `window.screen.bounds` 仍是物理整屏 `393×852`。`renderSize` 按物理屏建出 `852×393`（`2556×1179` px）的 Metal 画布，哪怕旋转后铺满浮窗（`640×360`），`canvas.transform` 也无法回到 `.identity`，而是强加二次缩放 `scale(0.916)` 叠加在外层旋转矩阵上，既浪费 GPU 像素又增加变换合成复杂度。

---

### 根因 4：`MPVMetalLayer` / `CAMetalLayer` + MoltenVK 行为澄清（避免误修）

**代码位置**：
- [MPVEngine.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/MPVEngine.swift#L88-L96)（`wid` 绑定 `CAMetalLayer` 指针）
- [PlaybackController.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackController.swift#L548)（`("video-rotate", "no")`）
- [PlaybackController.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackController.swift#L2997-L3001)（`renderSize` 固定为横屏尺寸的原因）
- [PlaybackController.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackController.swift#L3088-L3133)（`PlayerCanvasView` & `MPVMetalLayer`）

**关键技术事实**：
1. **MoltenVK / `libmpv` 不受祖先 `CALayer.transform` 干扰**：
   - MoltenVK 通过 `CAMetalLayer.naturalDrawableSizeMVK`（`self.bounds.size * self.contentsScale`）计算 `VkExtent2D`，并在 `vkGetPhysicalDeviceSurfaceCapabilitiesKHR` 中固定返回 `currentTransform = IDENTITY`；`mpv` 始终以 0° 水平渲染到 `2556×1179`（或浮窗 `max×min * scale`）的 `CAMetalDrawable` 纹理中。
   - 画面旋转和缩放完全由 CoreAnimation（`RenderServer`）按图层树矩阵乘积 $M_{\text{screen}} = M_{\text{stage}} \cdot M_{\text{host}} \cdot M_{\text{videoVC}} \cdot M_{\text{canvas}}$ 硬件合成完成。
   - **反证**：竖屏小窗播放时，`canvas.transform` 已经是非单位缩放矩阵 `Scale(0.5625, 0.5625)`，`MPVMetalLayer` 在 Gnoix 多任务浮窗中正常出画，说明 `MPVMetalLayer` 完整支持 CoreAnimation `transform`。
2. **为什么不能改用 `mpv` 的 `video-rotate=90`？**
   - 因 `MPVKit` 不支持运行期通知 `mpv` 变更 `CAMetalLayer` 尺寸，`canvas.bounds` 永远是横屏 `W_land × H_land`（如 `852×393`）。若对未旋转的横屏画布设 `video-rotate=90`，画面会被压进 `221×393` 的竖条，放大填屏会损失 2.17× 清晰度，且内嵌/外挂 ASS/SRT 字幕仍按横画布底部渲染，全部横歪 90°。
3. **真正需要规避的是「`_UIHostingView` 直接变换 + `UIViewControllerRepresentable` 尺寸失步」**：
   - 主方案（**Plan A**）用纯 `UIView` 中间层隔离 `_UIHostingView` 并打通 `PlayerVideoViewController` 几何同步，使 `_UIHostingView`、`PlayerVideoViewController.view`、`canvas` 全部归零为干净的 `.identity`（仅 `rotationStageView` 唯一一层做 90° 旋转），同时加入轻量几何诊断日志。
   - 若真机诊断显示在 Gnoix `CALayerHost` 环境下，嵌套在 SwiftUI `PlatformViewControllerHost` 内的 `MPVMetalLayer` 依然无法跟随祖先 `rotationStageView` 旋转，则一步切换至 **Plan B**（把 `PlayerVideoViewController` 提升为 `PlayerRotatableContainerViewController` 的纯 UIKit 底层兄弟视图，直接在 `canvas` 施加旋转+缩放矩阵，只对透明 SwiftUI 控制层做 `rotationStageView` 旋转）。

---

## 四、最小修复方案（零新增非弱 SwiftUICore 符号）

### 4.1 方案选型与符号安全红线核查

| 修复项 | 选用 API | 仓库现状 / 最低系统版本 | 新增非弱 `SwiftUICore` 符号 |
| :--- | :--- | :--- | :---: |
| 中间旋转隔离层 | `rotationStageView = UIView()` + `bounds/center/transform` | UIKit iOS 2.0+ | **0** |
| 禁用安全区冲突 | `insetsLayoutMarginsFromSafeArea = false` + `viewRespectsSystemMinimumLayoutMargins = false` + `additionalSafeAreaInsets` | UIKit iOS 11+（`Theme.swift:639` 已使用 `additionalSafeAreaInsets`） | **0** |
| ❌ **禁止**使用 `hostingController.safeAreaRegions = []` | `SwiftUI.SafeAreaRegions` (iOS 16.4+) | 全仓未引用，iOS 27 SDK 下会引入新非弱 `SwiftUICore` 符号 | **已主动规避** |
| ❌ **禁止**新增 `UIViewControllerRepresentable.sizeThatFits` | SwiftUI 协议要求 thunk | `PlayerVideoSurface` 当前未实现，改用 `.frame(width:height:)` + `updateUIViewController` 等效替代 | **已主动规避** |
| 隔离外层 `orientationState` 刷新 | 独立兄弟视图 `PlayerSystemChromeBridge`（仅用 `Color.clear` + 已有 3 个系统栏修饰符） | 均已在 `PlaybackControlsView.swift:456-458` 使用 | **0** |
| 视频层尺寸同步与浮窗 `renderSize` | `PlayerVideoSurface(playback:containerSize:)` + `view.window?.bounds.size` | 纯 Swift 值类型 + UIKit `UIView.bounds` | **0** |

### 4.2 Plan A（推荐最小修复）架构图

```mermaid
flowchart TB
    P["PlayerRotatableContainerViewController.view\nbounds = W×H (竖屏), transform = identity"]
    S["✅ rotationStageView: UIView (纯 UIKit 隔离层)\n伪横屏时：bounds = H×W, center = (W/2,H/2), transform = Rot(±π/2)\n正常时：bounds = W×H, center = (W/2,H/2), transform = identity\n唯一带旋转 transform 的图层!"]
    H["✅ hostingController.view (_UIHostingView)\n永远 transform = identity!\n永远 frame = bounds = (0, 0, H, W)!\ninsetsLayoutMarginsFromSafeArea = false\nadditionalSafeAreaInsets 抵消父级竖屏安全区"]
    C["✅ PlaybackControlsView\nlandscape = isPseudo || layoutSize.width > layoutSize.height\n显式计算 videoContainerSize = (H, W) 或 (W, inlineHeight)\n传给 PlayerVideoSurface + .frame(width:height:)"]
    V["✅ PlayerVideoViewController\nupdateUIViewController 响应 containerSize 变更 → 强制 applyGeometry\nrenderSize 优先取 window.bounds (适配 Gnoix 浮窗)\n伪横屏全屏时 canvas.transform = Scale(1, 1) = identity!"]

    P --> S --> H --> C --> V
```

---

## 五、具体修改文件与核心伪代码（Plan A）

共修改 **3 个文件**（零新增文件、零改动 `AppDelegate.swift` / `MPVEngine.swift` / `LocalPlayerView.swift` / `PlaybackGestureSurface.swift`）：

| # | 文件 | 改动职责 | 预计增量 |
| :-: | :--- | :--- | :---: |
| 1 | `Sources/HPlayer/PlayerWindow.swift` | ① `PlayerRotatableContainerViewController` 引入纯 UIKit `rotationStageView` 隔离 `_UIHostingView`，确保 `hostingController.view.transform == .identity`、`frame == bounds`；② 抵消 UIKit 竖屏安全区注入；③ 优化 `setPseudoAngle` 布局与动画收尾并记录几何诊断；④ 将 `PlayerFullScreenCoverContent` 中的 `orientationState` 系统栏位观察拆入独立兄弟视图 `PlayerSystemChromeBridge`，停止旋转/点屏时反复覆写 `hostingController.rootView` | ~55 行 |
| 2 | `Sources/HPlayer/PlaybackControlsView.swift` | ① `landscape` 与 `layoutSize` 加入 `orientationState.isPseudoLandscape` 防御不变量；② `videoLayer` 显式计算 `videoContainerSize` 并通过参数 + `.frame(width:height:)` 传给 `PlayerVideoSurface` | ~12 行 |
| 3 | `Sources/HPlayer/PlaybackController.swift` | ① `PlayerVideoSurface` 接收 `containerSize: CGSize` 并在 `updateUIViewController` 透传给 `PlayerVideoViewController`；② `PlayerVideoViewController` 新增 `setContainerSize(_:)` 强制驱动 `applyGeometry`（不再被 `aspect/stretch` 早退）；③ `renderSize` 优先取 `view.window?.bounds.size` 适配 Gnoix 浮窗 1:1 渲染；④ 写入节流 `video_geo` 诊断日志 | ~40 行 |

---

### 5.1 `Sources/HPlayer/PlayerWindow.swift`

#### 改动 1：`PlayerRotatableContainerViewController` 引入 `rotationStageView` 隔离层（[PlayerWindow.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlayerWindow.swift#L988-L1124)）

```swift
final class PlayerRotatableContainerViewController: UIViewController {
    private let rotationStageView = UIView()
    private let hostingController: UIHostingController<AnyView>
    private var pseudoAngle: CGFloat = 0
    private var cancellable: AnyCancellable?
    private var lastPublishedInsets = EdgeInsets()
    private var lastLoggedLayout = ""

    // ... init 与 childForStatusBar* 保持不变 ...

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

        // 抵消 UIKit 沿父 VC 链透传到子 hostingController 的残余安全区（伪横屏安全区由 pseudoSafeAreaInsets 精确提供；
        // 使用 UIKit iOS 11+ 原生 additionalSafeAreaInsets，避免引入 iOS 16.4+ SwiftUI safeAreaRegions 非弱符号）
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
                top: -inherited.top, left: -inherited.left,
                bottom: -inherited.bottom, right: -inherited.right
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
}
```

#### 改动 2：`PlayerFullScreenCoverContent` 拆分系统栏位观察，杜绝 `hostingController.rootView` 重赋风暴（[PlayerWindow.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlayerWindow.swift#L1141-L1174)）

```swift
/// 独立轻量观察者：仅负责同步外层 fullScreenCover 的状态栏 / 底边手势 / Home 条，
/// 避免每次 orientationState（pseudoAngle / pseudoSafeAreaInsets / hidesSystemOverlays）更新都触发
/// PlayerRotatableContainer.updateUIViewController 重建 AnyView 并覆写 hostingController.rootView。
private struct PlayerSystemChromeBridge: View {
    @ObservedObject private var orientationState = PlayerOrientationState.shared

    var body: some View {
        Color.clear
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
                        .environment(\.dismissPlayerWindow, { dismiss() })
                ),
                colorScheme: hostScheme
            )
            .ignoresSafeArea()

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
```

---

### 5.2 `Sources/HPlayer/PlaybackControlsView.swift`

#### 改动 1：`landscape` / `layoutSize` 增加伪横屏不变量（[PlaybackControlsView.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackControlsView.swift#L369-L380)）

```swift
        GeometryReader { geometry in
            let isPseudo = orientationState.isPseudoLandscape
            let systemInsets = isPseudo
                ? orientationState.pseudoSafeAreaInsets
                : geometry.safeAreaInsets
            GeometryReader { full in
                // 防御性不变量：伪横屏下保证 layoutSize 必为横屏宽高、landscape 必为 true，
                // 杜绝首帧/安全区过渡期误入竖屏 infoPage（标题、文件信息、小窗）被 90° 横转
                let rawSize = full.size
                let layoutSize = (isPseudo && rawSize.width <= rawSize.height)
                    ? CGSize(width: rawSize.height, height: rawSize.width)
                    : rawSize
                let landscape = isPseudo || layoutSize.width > layoutSize.height
                let insets = Self.layoutInsets(landscape: landscape, system: systemInsets)
```

#### 改动 2：`videoLayer` 显式透传 `containerSize` 与 `.frame(width:height:)` 给 `PlayerVideoSurface`（[PlaybackControlsView.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackControlsView.swift#L1771-L1788)）

```swift
    @ViewBuilder
    private func videoLayer(landscape: Bool, insets: EdgeInsets, width: CGFloat, inlineHeight: CGFloat, fullHeight: CGFloat) -> some View {
        let videoSize = CGSize(width: width, height: landscape ? fullHeight : inlineHeight)
        // ... 既有 hudInsets / levelWidth / boostWidth ...
        ZStack {
            Theme.playerBackground
            PlayerVideoSurface(playback: playback, containerSize: videoSize)
                .frame(width: videoSize.width, height: videoSize.height)
                .allowsHitTesting(false)
            // ... 其余子视图不变 ...
```
（对应 `L388` 调用处新增传参 `fullHeight: layoutSize.height`。）

---

### 5.3 `Sources/HPlayer/PlaybackController.swift`

#### 改动 1：`PlayerVideoSurface` 透传 `containerSize`（[PlaybackController.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackController.swift#L2954-L2975)）

```swift
struct PlayerVideoSurface: UIViewControllerRepresentable {
    @ObservedObject var playback: PlaybackController
    var containerSize: CGSize = .zero

    func makeUIViewController(context: Context) -> PlayerVideoViewController {
        let controller = PlayerVideoViewController()
        let playback = playback
        controller.onGeometry = { [weak playback, weak controller] picture, canvas in
            playback?.notePictureGeometry(picture: picture, canvas: canvas)
            if let screen = controller?.viewIfLoaded?.window?.screen {
                playback?.updateHDRDisplay(screen)
            }
        }
        playback.attach(layer: controller.metalLayer)
        playback.attachPictureInPicture(layer: controller.pictureInPictureLayer)
        return controller
    }

    func updateUIViewController(_ controller: PlayerVideoViewController, context: Context) {
        controller.setVideo(
            aspect: playback.displayAspect.map { CGFloat($0) },
            stretch: playback.aspect == .stretch,
            containerSize: containerSize
        )
    }
}
```

#### 改动 2：`PlayerVideoViewController` 解除早退、适配浮窗 `renderSize`、记录几何诊断（[PlaybackController.swift](file:///home/ubuntu/work/pan115-opt/Sources/HPlayer/PlaybackController.swift#L3001-L3086)）

```swift
    private var expectedContainerSize = CGSize.zero
    private var lastLoggedGeo = ""

    /// 视频显示比例、拉伸模式或外层容器尺寸任一变化时均重算几何（修复伪横屏下不触发 viewWillTransition 且比例不变导致早退的问题）
    func setVideo(aspect: CGFloat?, stretch: Bool, containerSize: CGSize = .zero) {
        let aspectChanged = aspect != videoAspect || stretch != self.stretch
        let sizeChanged = containerSize.width > 0 && containerSize.height > 0
            && (abs(containerSize.width - expectedContainerSize.width) > 0.5
                || abs(containerSize.height - expectedContainerSize.height) > 0.5)
        guard aspectChanged || sizeChanged else { return }
        videoAspect = aspect
        self.stretch = stretch
        if containerSize.width > 0, containerSize.height > 0 {
            expectedContainerSize = containerSize
        }
        guard isViewLoaded, !transitioning else { return }
        let target = resolvedContainerSize()
        applyGeometry(in: target)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !transitioning else { return }
        applyGeometry(in: resolvedContainerSize())
    }

    /// 优先采用 view.bounds.size；若在伪横屏首帧 view.bounds 尚未追上 SwiftUI 传入的 expectedContainerSize，
    /// 则先按有效尺寸对齐并标脏布局，杜绝视频卡死在旧竖屏小窗尺寸。
    private func resolvedContainerSize() -> CGSize {
        let boundsSize = view.bounds.size
        if boundsSize.width > 0, boundsSize.height > 0 {
            if expectedContainerSize.width > 0, expectedContainerSize.height > 0,
               (abs(boundsSize.width - expectedContainerSize.width) > 1
                || abs(boundsSize.height - expectedContainerSize.height) > 1) {
                view.setNeedsLayout()
            }
            return boundsSize
        }
        return expectedContainerSize
    }

    private func applyGeometry(in container: CGSize) {
        guard container.width > 0, container.height > 0 else { return }
        if renderSize == .zero {
            // 优先使用实际窗口 bounds（兼容 Gnoix 多任务浮窗），避免按物理全屏建画布导致浮窗横屏二次缩放
            let windowSize = view.window?.bounds.size ?? .zero
            let screenSize = view.window?.screen.bounds.size ?? UIScreen.main.bounds.size
            let reference: CGSize
            if windowSize.width > 0, windowSize.height > 0 {
                reference = windowSize
            } else if screenSize.width > 0, screenSize.height > 0 {
                reference = screenSize
            } else {
                reference = container
            }
            renderSize = CGSize(width: max(reference.width, reference.height),
                                height: min(reference.width, reference.height))
            canvas.bounds = CGRect(origin: .zero, size: renderSize)
        }
        let nativeScale = view.window?.screen.nativeScale ?? UIScreen.main.nativeScale
        if canvas.contentScaleFactor != nativeScale { canvas.contentScaleFactor = nativeScale }

        let placement = PlayerVideoGeometry.placement(canvas: renderSize, container: container,
                                                      aspect: videoAspect, stretch: stretch)
        let center = CGPoint(x: container.width / 2, y: container.height / 2)
        canvas.center = center
        canvas.transform = CGAffineTransform(scaleX: placement.scaleX, y: placement.scaleY)

        // ... stillHost 与 pictureInPictureLayer 逻辑保持不变 ...

        onGeometry?(stillHost.frame, canvas.frame)

        // 节流诊断日志：一次「复制播放诊断信息」即可直接核对所有层的真实尺寸与缩放
        let d = metalLayer.drawableSize
        let geo = "c=\(Int(container.width))x\(Int(container.height)) vb=\(Int(view.bounds.width))x\(Int(view.bounds.height)) r=\(Int(renderSize.width))x\(Int(renderSize.height)) s=\(String(format: "%.2f", placement.scaleX))x\(String(format: "%.2f", placement.scaleY)) draw=\(Int(d.width))x\(Int(d.height))"
        if geo != lastLoggedGeo {
            lastLoggedGeo = geo
            DebugLog.shared.recordOrientation("video_geo", geo)
        }
    }
```

---

## 六、应急逃生舱（Plan B：仅在 Plan A 真机日志证明 Gnoix `CALayerHost` 仍拒绝旋转 SwiftUI 内嵌 `CAMetalLayer` 时启用）

若按 Plan A 上机后，日志中已确认：
- `[layout] stage=852x393 hostB=852x393 hostF=852x393 hostId=true`
- `[video_geo] c=852x393 vb=852x393 r=852x393 s=1.00x1.00 draw=2556x1179`

但肉眼仍看到视频画面未随 `rotationStageView` 旋转（说明问题已被 100% 锁定为 SwiftUI `PlatformViewControllerHost` / Gnoix `CALayerHost` 对内嵌 `CAMetalLayer` 的祖先旋转合成限制），则切入 **Plan B（视控分离架构）**：

1. **视频层脱离 `UIHostingController`**：
   - 将 `PlayerVideoViewController` 改为 `PlayerRotatableContainerViewController` 的直接底层子控制器（`view` 始终在未旋转的竖屏窗口坐标系 `W×H` 中，不经过 SwiftUI `PlatformViewControllerHost`）；
   - 伪横屏（`pseudoAngle = ±π/2`）时，`PlayerVideoViewController` 直接对 `canvas`（`PlayerCanvasView` / `MPVMetalLayer`）和 `stillHost` 施加单步组合变换：
     ```swift
     let logicalContainer = isPseudo ? CGSize(width: container.height, height: container.width) : container
     let placement = PlayerVideoGeometry.placement(canvas: renderSize, container: logicalContainer,
                                                   aspect: videoAspect, stretch: stretch)
     canvas.center = CGPoint(x: container.width / 2, y: container.height / 2)
     canvas.transform = CGAffineTransform(rotationAngle: pseudoAngle)
         .scaledBy(x: placement.scaleX, y: placement.scaleY)
     ```
2. **仅对控制层做 `rotationStageView` 旋转**：
   - 上层 `hostingController.view` 背景透明（`Theme.playerBackground` 改为 `.clear`），承载 `PlaybackControlsView`（弹幕、手势、控制栏、弹出层、HUD），由 `rotationStageView` 旋转 `±π/2`。
   - 这样 `MPVMetalLayer` 完全脱离 SwiftUI 宿主，且 `canvas.bounds` 仍保持 1:1 原始清晰度 `renderSize`，字幕随 `MPVMetalLayer` 同步旋转。

> **为何首选 Plan A 而非直接上 Plan B？**  
> Plan A 仅改 3 个文件、约 100 行增量，不破坏 `LocalPlayerView` 对 `@StateObject playback` 的所有权、不拆分 `PlaybackControlsView` 的 ZStack（视频 → 画中画占位 → 弹幕 → 手势 → 控件 → HUD），直接根治已查明的 3 处确定性代码缺陷，并内置全链路几何诊断；只有在真机诊断 100% 证实 `CALayerHost` 限制时才值得承担 Plan B 的所有权重构成本。

---

## 七、验证要点与门禁清单

### 7.1 构建期 Mach-O 门禁（上机前必过，沿用 v1.11.6/v1.11.7 红线）

与 `v1.11.6`（`28620ba`）或 `v1.11.7`（`f4abf7b`）基线 IPA 对比：
1. **`LC_DYLD_CHAINED_FIXUPS` 非弱（`weak=0`）外部符号增量 = 0**（特别确认未引入 `SwiftUICore` `SafeAreaRegions` 或任何 `UIViewControllerRepresentable.sizeThatFits` 新符号）；
2. **`__TEXT,__swift5_typeref` 增幅 < 4 KB**；
3. **代码签名页校验 `bad_pages == 0`，chained fixup 链表 `nbad == 0`**。

### 7.2 真机验证矩阵（iOS 18.5 · 3 种运行形态）

| # | 场景 | 预期视觉表现 | 预期「复制播放诊断信息」关键日志 |
| :-: | :--- | :--- | :--- |
| 1 | **Gnoix 多任务浮窗（全屏竖窗，Code=101）自动进横屏** | 标题栏、进度条、按钮**与视频画面同步旋转 90°**，视频按比例铺满整屏、无竖屏 `infoPage` 残留、无局部裁切 | `[pseudo] enter angle=90`<br>`[layout] settled angle=90 vc=393x852 stage=852x393 hostB=852x393 hostF=852x393 hostId=true`<br>`[video_geo] c=852x393 vb=852x393 r=852x393 s=1.00x1.00` |
| 2 | **Gnoix 多任务浮窗（非全屏小浮窗，如 `360×620`）** | 视频与 UI 均按 `620×360` 铺满浮窗（不超出裁切、不偏心） | `[video_geo] c=620x360 vb=620x360 r=620x360 s=1.00x1.00` |
| 3 | **Gnoix 多任务浮窗：手动反复点「横屏 ↔ 竖屏」按钮 5 次** | 切竖屏立即恢复「顶部 16:9 小窗 + 下方 `infoPage`（标题/选集/文件信息）」且视频正确缩回 `s≈0.56`；再切横屏 0ms 满屏旋转，无残留黑边或停顿在局部 | 每次切换 `[layout]` 与 `[video_geo]` 的 `c` / `vb` / `s` 均精确对齐 |
| 4 | **画面比例切换（适应 / 铺满裁切 / 拉伸 / 16:9 / 4:3）+ 双指捏合缩放 + 字幕** | 伪横屏下切换任意画面比例、缩放与 ASS/SRT 字幕方向均与视频一致，无错位 | `pictureFrame` 与 `canvasFrame` 居中对齐 |
| 5 | **手势与控件交互（进度条拖动、左亮度右音量、双击快进、点开画质/倍速/字幕弹窗）** | 触摸坐标与视觉位置 100% 吻合；点屏隐藏/显示控制栏不引起画面闪烁或重新布局跳动 | 无重复 `rootView` 重建导致的布局抖动 |
| 6 | **原生 iOS / Gnoix 经典单开（真实系统横屏）回归** | 走真实 `requestGeometryUpdate` 横屏，不触发 `pseudo`；横竖屏切换与关闭淡出完全正常 | 无 `[pseudo]` 日志；`[layout] hostId=true` |
| 7 | **冷启动回归（多任务 + 经典单开）** | 零 1.67s 静默退出，正常进入主界面并开播 | 无 `dlopen` 符号绑定异常 |
