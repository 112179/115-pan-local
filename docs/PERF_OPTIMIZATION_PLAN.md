# pan115-opt（115-pan-local）性能与操作逻辑优化规划

> **目标运行环境**：iPhone · iOS 18.5 · Gnoix / LiveContainer 容器（2 核 ARM 约束、免 JIT 模式、宿主/客态共享 Jetsam 内存预算、dyld/路径 hook 与 XPC 开销放大）  
> **代码基线**：分支 `feat/hplayer-player`（`b5db7ef`，全仓库 53 个 Swift 文件约 47,744 行，其中 `Sources/HPlayer/*` 约 21,900 行）  
> **性质**：只输出架构与改造规划，不改动业务源码。

---

## 一、现状简要诊断

刚完成的 HPlayer 移植成功把播放内核切到了 `mpv / MPVKit + LocalStreamProxy` 体系，但在 **2 核 ARM Gnoix 容器 + iOS 18.5** 与 **pan115-local 原有业务模块衔接** 上，存在一批高影响的性能热点、功能短路与死代码堆积：

### A. 性能与容器资源瓶颈

| 维度 | 现状与定位（文件 + 行号 / 方法） | 根因与容器影响 |
| :--- | :--- | :--- |
| **SwiftUI 4–8Hz 全树重算** | `Sources/HPlayer/PlaybackController.swift:175-245`（35 个 `@Published` + `engineTime` 每 0.25s 手动 `objectWillChange.send()`）；`Sources/LocalPlayerView.swift:22,87-95`；`Sources/HPlayer/PlaybackControlsView.swift:221,1720,1773,2844`；`Sources/HPlayer/PlaybackController.swift:2938`（`PlayerVideoSurface`） | `PlaybackController` 每秒 4–8 次全量广播，触发 `LocalPlayerView` 每次 O(N×M) 重算 `items`（并读取 `@Observable` 的 `PlaybackHistoryStore.shared.entries`）、触发 4,396 行 `PlaybackControlsView` 整树 diff（含双层 `GeometryReader`、`PlayerVideoSurface.updateUIViewController`、`PlaybackGestureSurface.updateUIView`、竖屏 `UnifiedEpisodeShelf`）。手势拖动时 `@State adjustment` 更以 60–120Hz 触发全树重算。 |
| **`HPIcon` 递归 Mirror 反射** | `Sources/HPlayer/HPIconShim.swift:72-112,127-156`（`pointSize(from:)` → `mirrorSize(of:depth:)`）；调用方 `PlaybackControlsView.swift:3400`（`controlIcon`）、`4078-4099`（`GlassIconButton`）、`2456`、`HUD.swift:443` | iOS 18.5 未到 iOS 26 分支，凡未传 `explicitSize` 的 `HPIcon` 每次重算都执行最深 8 层的 `Swift.Mirror(reflecting: envFont)` 反射；叠加 4–8Hz 刷新，主线程每秒执行数十次反射。 |
| **控制栏显隐反复重建系统监听** | `Sources/HPlayer/PlaybackControlsView.swift:1792-1796,1844`（`if controlsVisible && !locked` 包裹 `PlayerStatusRow`）；`Sources/HPlayer/PlayerStatusClock.swift:16-19,133-247`（`NetworkKindMonitor`、`BatteryMonitor`）；`Sources/HPlayer/PlaybackController.swift:388` | 每次单击显/隐横屏控制栏都会销毁并重建 `NWPathMonitor`、新建串行队列、新建 `CTTelephonyNetworkInfo`（CommCenter XPC）及 3 个通知监听；且与 `PlaybackController.network` 并存两份 `NWPathMonitor`（后者监听 `isExpensive` 变化后甚至未重刷 mpv 缓存参数）。 |
| **启动首屏重初始化** | `Sources/App.swift:32-42,56-85`；`Sources/HPlayer/PlayerWarmup.swift:16-39`；`Sources/WebBrowserView.swift:30-60,886-889,917`；`Sources/WebUserScripts.swift:237-298`；`Sources/WebUserScriptsBuiltin.swift:1-13026`（~1 MB Base64 常量） | ① `RootView.task` 无 `id: auth.isLoggedIn`，且容器 2.5s 后无论是否播放视频都强行预热 `NWListener` / `MTLCreateSystemDefaultDevice()` / `AVAudioSession` / `MPVolumeView`；② `MainView` 首帧构造 `WebBrowserView()` 立即同步初始化 `WebUserScriptsStore.shared`，在 `@MainActor` 反序列化 ~750 KB JSON；③ ~750 KB 脚本塞在 `UserDefaults.standard`，拖慢全 App 偏好写入（含每 10s 进度保存）；④ `WebBrowserView` 在主页态（`isHome == true`）即挂载 `WKWebView` 启动 WebKit XPC 进程。 |
| **内存峰值与漏清理** | `Sources/HPlayer/LocalStreamProxy.swift:75,122-125,1472-1483,1727`（`StreamBlockCache.maxTotalBytes = 48 MiB`、`hlsMaxTotalCacheBytes = 20 MiB`）；`Sources/HPlayer/PictureInPicture.swift:333-355`（`grabStill`）；`Sources/HPlayer/MPVEngine.swift:368-420`；`Sources/HPlayer/PlaybackController.swift:52-85`（默认 `diskLarge = 20GB`） | ① `didReceiveMemoryWarningNotification` 仅清理 HLS 缓存，**完全未清 48 MiB `blockCache` 和 `prewarms`**，退出播放器也未释放；② 每次起播和 `willResignActive` 都执行 `PiP.grabStill()` → `rawVideoFrame()`，4K 单帧瞬时分配 ~37 MiB（而 `Info-xtool.plist` 未配 `UIBackgroundModes`）；③ 叠加 mpv 解码/帧缓冲，容器内易触发 Jetsam 杀进程。 |
| **主线程同步调 mpv 与高频轮询** | `Sources/HPlayer/PlaybackController.swift:2613-2716`（`checkHealth` 每秒同步 `mpv_get_property`）；`Sources/HPlayer/PlayerWindow.swift:646-660`（`startWatchdog` 打开后 15s 内 **10Hz** 投递 `MainActor`）；`Sources/HPlayer/PlaybackControlsView.swift:3530-3557`（500ms 轮询隐藏）；`Sources/HPlayer/PlaybackGestureSurface.swift:895`（每次 `onTouchDown` 唤醒 `CHHapticEngine`）；`Sources/Debug/DebugLog.swift:178-183`（`pendingChange` 非线程安全） | 2 核容器下主线程与 mpv 核锁、CoreHaptics XPC、无谓定时器频繁竞争。 |
| **mpv 软解与容器负载** | `Sources/HPlayer/PlaybackController.swift:499-560`（`engineOptions`）；`Sources/HPlayer/OnlineSubtitleService.swift:16-19,481-560`（`autoMatchEnabled` 默认 `true`；查找不存在的 `NotoSansSC-Regular.otf`） | 未对 2 核容器/低电量限制 `vd-lavc-threads` 和 `dither-depth`；视频无内嵌字幕时开播 450ms 后默认外发 4 个第三方字幕站点请求；`SubtitleFontManager` 每次查找缺失的 `NotoSansSC-Regular.otf`。 |

### B. 操作逻辑与移植遗留缺陷

| 维度 | 现状与定位（文件 + 行号 / 方法） | 具体问题 |
| :--- | :--- | :--- |
| **115 自动换链 / 重试被缓存短路** | `Sources/API115.swift:111-136,703-706`（`DirectLinkCache` 5 分钟 TTL 无 bypass）；`Sources/LocalPlayerView.swift:119-145,180-185`；`Sources/HPlayer/PlaybackController.swift:2066-2072`（`reopenInPlace`） | ① `downloadURL` 命中 5 分钟 `DirectLinkCache` 导致 `LocalStreamProxy` 403/首包超时换链和 `PlaybackController.recover()` **5 分钟内拿回同一条坏链**；② `LocalPlayerView.load` 对首集直接复用初始 `url`，点「重试」不会重新解析；③ `refresher` 闭包值捕获旧 `cookie`，不读 Keychain 最新值也不处理 `990001`；④ `reopenInPlace` 切硬/软解时漏传 `refreshStream`。 |
| **设置页与播放器完全脱节** | `Sources/SettingsView.swift:18-32,74-156`；`Sources/HPlayer/PlaybackGesturePrefs.swift:329-472`；`Sources/HPlayer/PlaybackGestureSettingsView.swift:5`（0 引用） | `SettingsView` 仍绑定旧 AetherEngine 的 9 个 `@AppStorage` 键（`player.longPress`/`doubleTap`/`dragSpan`/`autoHide`/`promptStart`/`vodSegment`/`hardware`/`subtitleScale`/`playMode`），新 HPlayer 全不认；而现成的 `PlaybackGestureSettingsView` 没有入口。 |
| **截图崩溃 & 投屏空壳卡死** | `Support/Info-xtool.plist` & `project.yml`（缺 `NSPhotoLibraryAddUsageDescription`）；`Sources/HPlayer/PlaybackController.swift:2061`；`Sources/HPlayer/PlaybackControlsView.swift:410,602,1900,3999`；`Sources/HPlayer/HPlayerCompat.swift:147-158` | ① 点截图调用 `PHPhotoLibrary.requestAuthorization(.addOnly)` 缺隐私描述，iOS 18.5 **直接 TCC 闪退**；② 横竖屏顶栏都显示投屏按钮，点开后 `showCastPicker = true` 渲染 `EmptyView()` 且取消 `hideTask`，状态卡死无关闭途径。 |
| **两套方向控制并存与独立窗边界** | `Sources/AppDelegate.swift:6-19,44-250`（`PlayerOrientation` 205 行死代码）；`Sources/HPlayer/PlayerWindow.swift:43,376-470,724-788`；`Sources/HPlayer/PlaybackControlsView.swift:471` | ① `PlayerOrientation` 残存风险；② `PlaybackControlsView.swift:471` 的 `.defersSystemGestures(on: .all)` 覆盖 `PlayerHostingController` 的 `[.bottom]`，导致 iOS 18.5 横屏下拉控制中心需滑两次；③ `PlayerWindowModifier` 的 `playerWindow(item:)` 只监听 `item != nil` 布尔变化，直接替换非空 `target` 不会重建内容；④ `beginExit` 全局关闭 `UIView.setAnimationsEnabled(false)` 依赖回调恢复；⑤ 仍使用已废弃的 `scene.interfaceOrientation`。 |
| **播放列表 / 跳过片头片尾 / 历史边界** | `Sources/LocalPlayerView.swift:67-69,100-112,165-170,199-231`；`Sources/PlaybackControlsView.swift:326,545-548`；`Sources/BrowserView.swift:560,638,1423-1474`；`Sources/PlaybackPlaylist.swift:403`；`Sources/PlaybackHistory.swift:438` | ① `PlaybackControlsView` 用 `player.autoPlayNext`（默认 `true`）覆盖了 `SettingsView` 的 `player.playMode`（默认 `.off`，支持单集/列表循环/随机）；② 跳过片头 `>= 15s` 时 `start > 10` 误显示「继续播放」提示；③ 跳过片尾 seek 到 `duration - 0.25` 被钳制到 `duration - 1`，与 `SleepTimer.episodeEnd`（`duration - 1.5`）冲突，且往回拖进度不重置 `didSkipOutro`；④ 播放中回拖进度因 `allowRewind: !resumeEnabled || force` 不会落盘。 |
| **移植遗留死代码与过期构建元数据** | `Sources/HPlayer/HPlayerCompat.swift`（359 行）；`Components.swift`（167 行）；`ScrollEffects.swift`（80 行）；`DesignComponents.swift`（781 行大部无用）；`Theme.swift:451-760`；`ci/patch_aether.py`；`Package.resolved`（仍锁 AetherEngine） | 约 2,000+ 行死代码/空壳类型推高 Swift 类型检查时间与 IPA 体积；`project.yml` 缺 `HPlayerIcons.ttf` 与 `UIAppFonts` 声明。 |

---

## 二、分级优化项（P0 / P1 / P2）

### P0 — 必须优先修复（严重卡顿 / 闪退 / 核心功能失效 / 内存 OOM 风险）

#### P0-1：修复 115 自动换链、失败重试与 Cookie 刷新链路
- **问题**：
  1. `API115.downloadURL(pickcode:)` 无条件命中 5 分钟 `DirectLinkCache`，导致 `LocalStreamProxy` 403/首包超时自动换链和 `PlaybackController.recover()` 重连在 5 分钟内拿回同一失效 URL；
  2. `LocalPlayerView.load(pickcode:)` 对首集 `target == pickcode` 直接复用外部传入的旧 `url`，点击「重试」永不重新解析；
  3. `refresher` / `streamRefresher` 捕获了进页时的静态 `cookie` 字符串；
  4. `PlaybackController.reopenInPlace()` 切换解码方式后丢失 `streamRefresher`。
- **改法**：
  1. 为 `API115.downloadURL(pickcode:bypassCache: Bool = false)` 增加 `bypassCache` 参数，并给 `DirectLinkCache` 增加 `invalidate(_ pickcode: String)`；所有 `refresher`、`streamRefresher`、`retryCurrent()` 强制传 `bypassCache: true`（或在进入 `refresher` 前先 `invalidate`）；
  2. `LocalPlayerView` 增加 `initialURLConsumed: Bool`（或 `forceFresh: Bool`）状态，仅首次打开首集时复用传入 `url`，重试（`retryCurrent`）和切回该集一律走 `downloadURL(pickcode:bypassCache: true)`；
  3. `refresher` / `streamRefresher` 每次调用时动态从 `Keychain.read("cookie115")` 读取最新 Cookie 并重新生成 `direct115Headers(cookie:)`；捕获 `API115Error.sessionExpired` 时通过回调通知 `AuthStore.logout()` 并向用户展示明确登录失效提示；
  4. 修复 `PlaybackController.reopenInPlace()` 补传 `refreshStream: streamRefresher`、`title: currentTitle`、`subtitleIdentifier: currentSubtitleIdentifier`。
- **涉及文件**：`Sources/API115.swift`（`111-136, 703-770`）、`Sources/LocalPlayerView.swift`（`115-190`）、`Sources/HPlayer/PlaybackController.swift`（`2066-2075`）
- **预期收益**：115 CDN 偶发 403 / 节点黑洞 / 限流可在 2–5 秒内真正切换到新直链并无感续传；首集过期点重试 100% 生效；切换软硬解不丢刷新能力。
- **风险/验证方法**：风险低（注意避免正常打开同一视频 5 分钟内误失效缓存，仅重试/换链时 bypass）。验证：真机或模拟 403 响应测试 5 分钟内强制 `renew` 是否真正向 `proapi.115.com` 发起新解析并拿到新 URL；切软硬解后触发 403 验证 `streamRefresher` 仍有效。

#### P0-2：修复 iOS 18.5 截图 TCC 闪退、投屏空壳卡死与无效画质按钮
- **问题**：
  1. `Support/Info-xtool.plist` 与 `project.yml` 均缺少 `NSPhotoLibraryAddUsageDescription`，点截图按钮调用 `PHPhotoLibrary.requestAuthorization(for: .addOnly)` 在真机 iOS 18.5 触发 TCC 闪退；
  2. 横竖屏顶栏均渲染投屏按钮，点击后 `showCastPicker = true` 展示 `EmptyView()` 并取消 `hideTask`，状态卡死；
  3. `LocalPlayerView` 传入 `qualities: []`，但横屏 `HD` 按钮与竖屏「原画」胶囊仍占位。
- **改法**：
  1. 在 `Support/Info-xtool.plist` 和 `project.yml` 同步补齐 `NSPhotoLibraryAddUsageDescription`（如「用于保存视频截图到相册」），同时同步 `project.yml` 加入 `Support/HPlayerIcons.ttf` 与 `UIAppFonts`；
  2. 为 `PlaybackControlsView` 增加 `showsCastButton: Bool = false`（或直接移除空壳投屏入口与 `showCastPicker`），115 播放页默认不显示投屏按钮；
  3. 横屏底栏仅在 `!qualities.isEmpty` 时渲染 `HD` 画质按钮；竖屏快捷栏在 `qualities.isEmpty` 时隐藏画质胶囊（或替换为「连播模式 / 手势设置」快捷入口）。
- **涉及文件**：`Support/Info-xtool.plist`、`project.yml`、`Sources/HPlayer/PlaybackControlsView.swift`（`407-432, 602-615, 741-746, 1900-1915, 2131, 3999-4007`）
- **预期收益**：消除 100% 必现的真机崩溃点与交互死路，界面精简无误导入口。
- **风险/验证方法**：风险极低。验证：Gnoix 真机点击截图弹出系统「仅添加照片」权限框并保存成功；横竖屏顶栏无死按钮、底栏无无意义空画质菜单。

#### P0-3：消除 `HPIcon` 递归 Mirror 反射与高频 SwiftUI 全树重算
- **问题**：
  1. `HPIcon` 未传 `explicitSize` 时每帧重算执行深度 8 层 `Mirror(reflecting: envFont)`；
  2. `PlaybackController` 35 个 `@Published` + `engineTime` 每 0.25s `objectWillChange.send()` 导致 `LocalPlayerView`、4,396 行 `PlaybackControlsView`、`PlayerVideoSurface`、`PlaybackGestureSurface` 每秒 4–8 次整树刷新；
  3. `LocalPlayerView.items` 每次重算都 O(N×M) 查询 `PlaybackHistoryStore.shared.progress(for:)`，且每 10s 保存进度时通过 `@Observable` 连锁刷新后台隐藏的 `BrowserList`。
- **改法**：
  1. **立刻止血 `HPIcon`**：为 `PlaybackControlsView.controlIcon`、`GlassIconButton`、`onlineSubtitleSearchButton`、`HUD.swift:443` 等所有调用点显式传入 `size:`（或通过 `.environment(\.hpIconSize, size)` 传递），在 `HPIconFont.pointSize(from:)` 中增加 `Font` 哈希/静态表缓存或彻底移除 `mirrorSize` 反射；
  2. **拆离播放高频状态（Clock / Transport Store）**：把 `PlaybackController` 中高频变化的字段（`currentTime`、`bufferedUntil`、`cachedSeconds`、`downloadSpeed`、`engineTime`）抽离到一个独立的 `@Observable`（或轻量 `ObservableObject`）子对象 `PlaybackTimelineState`（仅由进度条 `PlayerTimelineBar`、`PlayerStatusRow` 网速、`BufferingOverlay`、`FileInfoCacheRow` 局部订阅），主 `PlaybackController` 仅在低频状态变化（`playing`、`buffering`、`ended`、`duration`、`tracks`、`rate`、`aspect`、`error`、`notice`）时通知，且仅当 `engineTime` 供 UI 测试使用时才发通知（Release 模式不因 `engineTime` 发 `objectWillChange`）；
  3. **隔断 `LocalPlayerView` 与 `PlaybackHistoryStore` 的高频联动**：`LocalPlayerView` 不直接持有 `@StateObject` 驱动 `body` 内的 `items` 重建，改将 `items` 缓存为 `@State private var playlistItems: [PlaybackListItem]`，仅在 `currentPickcode` / 队列变化 / 切集保存后刷新一次；进度监听改用 Combine `.sink` 订阅 `PlaybackTimelineState` 或定时回调，不触碰 `LocalPlayerView.body`；
  4. **`PlayerVideoSurface` 去掉 `@ObservedObject var playback`**：改为普通引用 + 仅传 `displayAspect: CGFloat?` 与 `stretch: Bool` 两个值参数（或用 `Equatable` 包装），避免每秒 4–8 次调用 `updateUIViewController`；
  5. **`PlaybackGestureSurface.updateUIView` 门控 `accessibilityValue`**：仅当 `UIAccessibility.isVoiceOverRunning || exposesDiagnosticStatus` 时才计算并写入 `gestureStatus`，避免常态每秒写 UIKit AX 属性；手势拖拽态的 `adjustment` 下沉到独立 `PlayerGestureHUDHost` 子视图，避免 60–120Hz 拖拽重算整个 `PlaybackControlsView`。
- **涉及文件**：`Sources/HPlayer/HPIconShim.swift`（`72-156`）、`Sources/HPlayer/PlaybackController.swift`（`175-245, 2320-2380, 2938-2958`）、`Sources/HPlayer/PlaybackControlsView.swift`（`221, 1720-1850, 2844, 3400, 3561, 4078`）、`Sources/LocalPlayerView.swift`（`22-97`）、`Sources/HPlayer/PlaybackGestureSurface.swift`（`933-955`）
- **预期收益**：正常播放期间主线程 CPU 占用降低 **50%–70%**（尤其 2 核容器下彻底消除控制栏/字幕弹出时掉帧与发烫）；手势拖动跟手度显著提升。
- **风险/验证方法**：拆分状态对象时注意 `dragging` / `PlayerScrubber` / `SleepTimer.episodeEnd` / `skipOutro` 仍能准确收到时间回调。验证：Xcode Instruments / Time Profiler 或主线程帧率采样确认播放态 `PlaybackControlsView.body` 从 4–8 次/秒降至 **0 次/秒**（仅进度条局部 2–4Hz 更新）；手势快进/亮度/音量/倍速全流程回归。

#### P0-4：控制 `LocalStreamProxy` 与 `PictureInPicture` 内存峰值，防 Gnoix 容器 Jetsam 杀进程
- **问题**：
  1. `LocalStreamProxy.blockCache` 上限 48 MiB 且 `didReceiveMemoryWarningNotification`（`purgeHLSCachesOnMemoryWarning()`）**漏清 `blockCache` 和 `prewarms`**；退出播放后 48 MiB 一直常驻内存；
  2. `PlayerPictureInPicture.grabStill()` 在每次起播首帧后和每次退后台时调用 `engine.rawVideoFrame()`，4K 视频瞬时拷贝 ~33 MiB BGR0 + 3.6 MiB BGRA；而 `Info-xtool.plist` 未配 `UIBackgroundModes: audio`，在 Gnoix 容器里 PiP 并非刚需却制造高额尖峰；
  3. 磁盘缓存默认 `CacheStorageMode.diskLarge`（20GB / back 1GB）与 `ReadaheadLevel.tenMinutes`（600s），在容器环境中容易积压存储与 I/O。
- **改法**：
  1. **分级缓存上限**：在 `LocalStreamProxy` 按 `RuntimeEnvironment.isContainer` 收敛内存预算：
     - `StreamBlockCache.maxTotalBytes`：容器 **16 MiB**（原生 32–48 MiB），`headPinBytes` / `tailPinBytes` 收敛为 2 MiB；
     - `hlsMaxTotalCacheBytes`：容器 **8 MiB**（原生 20 MiB），`hlsPrefetchConcurrency` 容器降为 2；
     - `ProxyConnection.pauseBytes / resumeBytes`：容器 **2 MiB / 512 KiB**；
  2. **补齐内存清理钩子**：在 `didReceiveMemoryWarningNotification` 中增加 `blockCache.purgeNonPinned()`（或 `purgeAll()`）并取消全部 `prewarms`；新增 `LocalStreamProxy.shared.releasePlaybackCaches(keepingStreamID:)`，在 `PlaybackController.stop()` / 关闭播放器窗口时释放 `blockCache`、HLS 缓存与预热任务；
  3. **收敛 PiP 引导帧开销**：
     - 评估是否保留 PiP：若不启用后台 PiP（或容器内 `RuntimeEnvironment.isContainer` 默认关闭 `autoPictureInPicture`），则在 `PictureInPictureSettings.supported` 增加容器/Info.plist `UIBackgroundModes` 检查，未启用时不创建 `PlayerPictureInPicture` 且完全不触发 `grabStill()`；
     - 若需保留 PiP，仅在用户主动点击 PiP 按钮或真正开启 `autoPictureInPicture` 时按需截帧，并将 `PiPFrames.still` 缩图 `maxWidth` 从 1280 降至 640，且避免在起播首帧立即无条件抓 4K 全分辨率帧；
  4. **容器默认磁盘缓存档位**：`CacheStorageMode.saved` 与 `ReadaheadLevel.saved` 在未由用户显式设置且 `RuntimeEnvironment.isContainer == true` 时，默认使用 `.disk`（2GB，back 256 MiB）和 `.fiveMinutes`（300s，或 `.oneMinute` 60s），仍允许用户在面板手动切回更大档位。
- **涉及文件**：`Sources/HPlayer/LocalStreamProxy.swift`（`73-77, 122-125, 1472-1483, 1725-1728, 2616-2617`）、`Sources/HPlayer/PictureInPicture.swift`（`13-24, 224, 333-355`）、`Sources/HPlayer/PlaybackController.swift`（`43-85, 1220, 2257`）
- **预期收益**：4K 播放期间常驻内存峰值下降 **60–85 MiB**（消除 37 MiB 起播尖峰 + 48 MiB 代理残留），显著降低 Gnoix 容器切集/长播被 Jetsam 强杀的概率。
- **风险/验证方法**：风险低（16 MiB `blockCache` 仍足以覆盖 MP4 moov + MKV Cues + 首段预热）。验证：连播 5 部 4K 原画视频并反复 seek/切集/关播，监控常驻内存峰值与关播后回落幅度；模拟 Memory Warning 确认 `blockCache.totalBytes` 立即归零。

#### P0-5：修复 `PlayerStatusRow` 系统监听重建风暴 & 合并双份 `NWPathMonitor`
- **问题**：
  1. `PlayerStatusRow` 位于 `if controlsVisible && !locked` 分支内，每次单击显/隐控制栏就销毁并重建 `NWPathMonitor`、`DispatchQueue`、`CTTelephonyNetworkInfo`（CommCenter XPC）与电池监听；
  2. `PlaybackController` 另建了一份独立的 `NWPathMonitor`，两份监控并行消耗系统资源。
- **改法**：
  1. 提取轻量单例 `PlayerDeviceStatusMonitor.shared`（合并单一 `NWPathMonitor` + 懒加载 `CTTelephonyNetworkInfo` + `BatteryMonitor`），由播放窗口生命周期统一 `acquire()` / `release()` 引用计数启停（无播放器打开时零监听、零线程；控制栏显隐仅改 `opacity`/局部视图，不重建任何系统监控器）；
  2. `PlaybackController` 直接订阅 `PlayerDeviceStatusMonitor.shared.isExpensive`，且在 Wi-Fi ↔ 蜂窝切换时动态调用 `applyCacheOptions(engine)`。
- **涉及文件**：`Sources/HPlayer/PlayerStatusClock.swift`（`12-248`）、`Sources/HPlayer/PlaybackController.swift`（`388-395, 868-898`）、`Sources/HPlayer/PlaybackControlsView.swift`（`1844`）
- **预期收益**：彻底消除每次轻点画面产生的 CommCenter XPC + 网络路径监控线程抖动；播放中 Wi-Fi 切 5G 自动收敛预读缓存省流量。
- **风险/验证方法**：验证引用计数释放逻辑（打开/关闭播放器 10 次后确认 `NWPathMonitor` 已 `cancel()` 且无内存泄漏）；横屏连续单击显隐控制栏 20 次无卡顿。

#### P0-6：统一 `SettingsView` 与 HPlayer 偏好源，修复播放列表/连播/跳过片头片尾边界
- **问题**：
  1. `SettingsView.swift` 仍有 9 个旧 AetherEngine `@AppStorage` 键完全失效，而 `PlaybackGestureSettingsView` 已移植却无入口；
  2. `PlaybackControlsView` 用 `@AppStorage("player.autoPlayNext")`（默认 `true`）覆盖了 `SettingsView` 与 `PlaybackPlaylistBridge` 的 5 种 `PlaybackPlayMode`（默认 `.off`，含单集/列表循环/随机）；
  3. 跳过片头 `start > 10` 判断错误导致 15s+ 片头显示「继续播放」；跳过片尾跳到 `duration - 0.25` 被钳制至 `duration - 1` 与 `SleepTimer.episodeEnd`（`duration - 1.5`）冲突，且往回拖进度不重置 `didSkipOutro`；播放中往回拖进度因 `allowRewind: !resumeEnabled || force` 在每 10s 自动保存时被忽略。
- **改法**：
  1. **重构 `SettingsView` 播放器分区**：
     - 删除失效旧键（`player.promptStart`、`player.vodSegment`、`player.longPress`、`player.doubleTap`、`player.dragSpan`、`player.autoHide`、`player.subtitleScale`、`player.hardware`）；
     - 接入 `NavigationLink("播放手势") { PlaybackGestureSettingsView() }`（显示 `PlaybackGestureStore.shared.settings.summaryText`）；
     - 将「硬件解码」「提前缓存」「缓存上限」「自动 HDR」「字幕样式」「自动匹配在线字幕」直接绑定到 HPlayer 真实的 `VideoDecoding` / `ReadaheadLevel` / `CacheStorageMode` / `PlaybackHDR` / `SubtitleStyle` / `OnlineSubtitlePrefs`；
  2. **统一连播与 `PlaybackPlayMode` 单一真相源**：
     - 移除 `PlaybackControlsView` 独立的 `@AppStorage("player.autoPlayNext")` 决策逻辑，改为回调 `onPlaybackEnded` 给 `LocalPlayerView`，由 `LocalPlayerView` 统一调用 `PlaybackPlaylistBridge` 按 `playMode`（`.off` / `.sequential` / `.repeatAll` / `.repeatOne` / `.shuffle`）决定是否切集或单集重播（`.repeatOne` 直接 `playback.seek(to: 0)` 重播，无需重走网络建连）；
     - 同步移除 `BrowserView.swift` 里已失效的 `handlePlaylistRequest` + `onChange(of: playlistBridge.pendingRequest)` 二次换集通道（改由 `LocalPlayerView` 内部无缝切集并复用同一 `PlayerWindow` 与 `MPVEngine`，避免重建引擎与黑屏闪动）；
     - 播放器选集面板里的「自动连播」开关直接映射到 `PlaybackPlaylistBridge` 的 `playMode`（关闭 ↔ 顺序，或直接展示 5 模式菜单）；
  3. **修正跳过片头/片尾与续播边界**：
     - `startPosition(for:)` 返回结构化枚举 `enum StartReason { case resume(Double), skipIntro(Double), beginning }`，彻底消除 `start > 10` 猜测造成的提示文案错乱；
     - 跳过片尾改为：先检查 `SleepTimer != .episodeEnd` 且 `!dragging` 且 `playback.confirmedTime != nil`，触发后若 `playMode != .off` 且存在下一集（或单集循环），直接执行保存完成状态 + 切下一集（或单集重播），无下一集时才跳至结尾暂停，不再依赖 `duration - 0.25` 曲线触发 EOF；当用户主动往回 seek 到 `duration - skipOutroSeconds - 5` 之前时重置 `didSkipOutro = false`；
     - `LocalPlayerView.saveProgress` 增加：仅在 `confirmedTime != nil` 且非起播前 3 秒内记录；一旦起播续播 seek 已落定（`playback.hasPlayed && playback.confirmedTime != nil`），允许 `allowRewind: true` 正确持久化用户手动回拖的新位置；且统一 10s 保存阈值与 `resumePosition` 阈值（如均 > 10s）。
- **涉及文件**：`Sources/SettingsView.swift`（`18-165`）、`Sources/LocalPlayerView.swift`（`32-235`）、`Sources/HPlayer/PlaybackControlsView.swift`（`326, 545-558, 1210, 2875`）、`Sources/BrowserView.swift`（`557-570, 636-650, 1423-1474`）、`Sources/PlaybackPlaylist.swift`
- **预期收益**：设置页每一项“所见即所得”；单集循环/列表循环/随机/关闭连播全部生效；跳过片头/片尾与睡眠定时不再打架；回拖进度不丢失；切集不重建 `MPVEngine` 更快更稳。
- **风险/验证方法**：注意保留 `Tests/playlist_logic` 纯逻辑单元测试兼容（不破坏 `PlaybackPlaylistBridge` 既有 API 语义）。验证：运行 `Tests/playlist_logic/run.sh`；真机逐一验证 5 种 `playMode`、跳过片头 15s/30s 文案、跳过片尾 + 定时「本集结束」叠加、回拖后强杀续播。

#### P0-7：收敛方向控制为单一真相源（删旧 `PlayerOrientation` + 修 iOS 18.5 边缘手势与 `PlayerWindow` 边界）
- **问题**：
  1. `AppDelegate.swift` 遗留 205 行 `enum PlayerOrientation` 与 `PlayerWindowController` 并存；
  2. `PlaybackControlsView.swift:471` 写了 `.defersSystemGestures(on: isLandscapeWindow ? .all : [])`，覆盖 `PlayerHostingController` 的 `[.bottom]`，导致 iOS 18.5 横屏下拉控制中心需滑两次；
  3. `PlayerWindow.swift` 使用已废弃的 `scene.interfaceOrientation`（旋转中滞后），且 `beginExit` 全局关闭 `UIView.setAnimationsEnabled(false)` 若遇到异常分支存在风险；
  4. `PlayerWindowModifier.playerWindow(item:)` 只监听 `item != nil` 布尔变化，替换非空 `item` 时不会更新窗口根视图。
- **改法**：
  1. **删除 `AppDelegate.swift` 中不再调用的 `enum PlayerOrientation`**，将 `AppDelegate.orientationLock` 收敛为只读 `.portrait`（主窗锁竖屏），`supportedInterfaceOrientationsFor` 显式处理 `window is PlayerWindow`、`window == nil` 时同时检查 `PlayerWindowController.shared.window ?? PlayerWindowController.shared.exitingWindow` 的 `allowedOrientations`；
  2. 将 `PlaybackControlsView.swift:471` 改为 `.defersSystemGestures(on: isLandscapeWindow ? .bottom : [])`，与 `PlayerHostingController` 保持一致（底边防误触回桌面、顶边正常下拉控制中心）；
  3. `PlayerWindowController` 中方向检测统一改用 `scene.effectiveGeometry.interfaceOrientation`（iOS 16+ 准确值），并在 `exitingWindow` 任何异常退出/scene 失活路径加上 `defer` / 兜底保护确保 `resumeAnimationsAfterExit()` 必被恢复；
  4. 若后续仍有 `playerWindow(item:)` 原地换项场景，给 `PlayerWindowModifier` 增加 `itemID` 变化监听更新 `host.rootView`（与 P0-6 配合后正常切集在 `LocalPlayerView` 内完成，不再需要重建窗口）。
- **涉及文件**：`Sources/AppDelegate.swift`（`4-250`）、`Sources/HPlayer/PlayerWindow.swift`（`43, 224, 376-520, 560-615, 724-788`）、`Sources/HPlayer/PlaybackControlsView.swift`（`471`）
- **预期收益**：彻底消除两套方向控制打架隐患；iOS 18.5 横屏下拉控制中心一次即出；横屏转竖屏关闭更快更稳、永不卡死全局动画。
- **风险/验证方法**：真机反复测试：竖屏进横屏播 → 点关闭回竖屏 → 立刻 0.2s 内再次点开另一视频（验证 `abandonExit()` 与动画恢复）；横屏内切竖屏小窗 → 再切横屏 → 下拉控制中心与底边快进不冲突。

---

### P1 — 高价值性能与体验优化（启动提速 / 降低 2 核 CPU 与发热 / 净化主线程）

#### P1-1：重排启动预热顺序，实现“零首屏负担”的按需预热
- **问题**：
  1. `App.swift:32-42` 的 `.task` 在容器启动 2.5s 后无论用户是否打算看视频都无条件执行 `PlayerWarmup.prepare()`，拉起 `NWListener`、`MTLCreateSystemDefaultDevice()`、`AVAudioSession`、`MPVolumeView`；且未登录时 `.task` 退出后，扫码登录成功也不会再触发；
  2. `PlayerWarmup.prepare()`、`PlaybackController.init()`、`createEngineInBackground()` 三处重复调用 `SubtitleFontManager.prepareSubtitleFontDirectory()`。
- **改法**：
  1. **移除 `App.swift` 冷启动的自动 `PlayerWarmup.prepare()`**；改为在用户首次点击可播放文件（`BrowserView.resolve` / `playHistoryEntry`）发起 `downloadURL` 网络请求的**同一瞬间并行调用 `PlayerWarmup.prepare()`**（利用 150–400ms 的 115 API 网络往返窗口并发完成 `NWListener` + `PlayerDiskCache` + `AVAudioSession` + `Metal` 预热，用户无感知且非播放场景零开销）；
  2. `PlayerWarmup.prepare()` 内部移除无用的 `MPVolumeView` 临时实例创建（真正可见时 `PlayerWindow.installVolumeHUDGuard()` 会创建），并统一将 `SubtitleFontManager` 校验收敛到一处带一次缓存；
  3. 给 `LocalStreamProxy` 增加空闲自动休眠（可选）：若无活跃播放器超过 5 分钟且退到后台，释放空闲 `NWListener` 避免每次回前台都跑 `connect()` 探测。
- **涉及文件**：`Sources/App.swift`（`32-42`）、`Sources/HPlayer/PlayerWarmup.swift`（`16-39`）、`Sources/BrowserView.swift`（`1380-1410, 1485-1505`）、`Sources/HPlayer/LocalStreamProxy.swift`（`116-120`）
- **预期收益**：Gnoix 容器冷启动首屏 TTI 减少 **300–800ms**，纯浏览云盘/管理任务/刷网页时节省 ~15–25 MiB 内存与 Metal/音频驱动初始化开销。
- **风险/验证方法**：首次点视频的起播耗时与原预热方案对比，确保落在直链解析耗时内（< +50ms 差异）。

#### P1-2：拆离 `WebUserScriptsBuiltin.swift`（13k 行常量）与惰性化 `WebBrowserView`
- **问题**：
  1. `Sources/WebUserScriptsBuiltin.swift` 为 13,026 行（~1 MB）Base64 Swift 字符串常量，常驻可执行文件内存段，且 `WebUserScriptsStore` 解码后 JSON 序列化塞入 `UserDefaults.standard`（~750 KB），拖慢全 App 的 `UserDefaults` 写入（`cfprefsd` 整文件重写）并加重容器文件 hook 开销；
  2. `MainView`（`TabView`）首帧构造 `WebBrowserView()` 立即同步访问 `WebUserScriptsStore.shared` 在主线程反序列化 ~750 KB JSON；
  3. `WebBrowserView` 在 `isHome == true`（只显示书签主页）时就已经通过 `@StateObject private var model = WebBrowserModel()` 创建了 `WKWebView` 并挂入视图树，拉起 WebKit `WebContent` / `Networking` 进程。
- **改法**：
  1. 将内置 SHub 脚本从 Swift 源码大字面量迁移为打包资源文件（如 `Support/Resources/shub.user.js` 或 gzip 压缩 `.js.gz`，编译期不再 parse 13k 行源码，也不占用 `__TEXT` 常驻页），`WebUserScriptsBuiltin.shubCode()` 改为按需从 `Bundle.main` 读取解压；
  2. `WebUserScriptsStore` 持久化从 `UserDefaults.standard` 迁移至独立文件 `Application Support/web_user_scripts.json`（首次启动从旧 `UserDefaults` key 一次性迁移并删除旧键），彻底为 `UserDefaults.standard` 瘦身；
  3. `WebUserScriptsStore` 改为惰性初始化（不在 `WebBrowserView` 结构体属性里急切求值，改为在 `WebBrowserView.task` / 首次真正打开网页或脚本管理页时后台异步加载）；
  4. `WebBrowserModel` 惰性创建 `WKWebView`（`private var _webView: WKWebView?`），`isHome == true` 时不渲染 `WebViewContainer`、不初始化 `WKWebView`，仅当用户提交 URL / 点书签进入网页时才实例化。
- **涉及文件**：`Sources/WebUserScriptsBuiltin.swift`、`Sources/WebUserScripts.swift`（`237-305`）、`Sources/WebBrowserView.swift`（`30-80, 886-930`）、`Package.swift` / `project.yml`（资源声明）
- **预期收益**：全 App 冷启动主线程耗时明显下降；`UserDefaults.standard` 体积从 ~750 KB 降至 < 15 KB（每 10s 保存播放历史写入加速）；未打开网页时节省完整 WebKit 进程组（~30–60 MiB）；Swift 增量编译速度显著提升。
- **风险/验证方法**：注意 xtool（Linux SPM 构建）对 `Bundle.module` vs `Bundle.main` 资源路径的兼容性（优先验证 `xtool dev build` 打包后 `.app` 内资源路径）。验证：升级覆盖安装后原有用户脚本、启用开关与 `GM` 存储零丢失；未点网页 Tab 时无 `WebContent` 进程。

#### P1-3：清理后台高频定时器与主线程同步 mpv 锁调用
- **问题**：
  1. `PlayerWindowController.startWatchdog()`（`PlayerWindow.swift:646-660`）每次打开播放器跑 15s、每 **100ms（10Hz）** 往 `MainActor` 发空闭包，属原型调试遗留；
  2. `PlaybackControlsView.revealControls()`（`PlaybackControlsView.swift:3544-3557`）控制栏显示期间每 500ms 在主线程轮询；
  3. `PlaybackController.checkHealth()`（`PlaybackController.swift:2624-2716`）每秒在 `@MainActor` 同步调用 `engine?.double("avsync")`、`engine?.int("cache-speed")`、`engine?.flag("eof-reached")`（`mpv_get_property` 需抢占 mpv 核锁，seek/切流期直接卡死主线程与手势），且用户暂停时依然每秒空转；
  4. `TasksView` 轮询未判断 `PlayerWindowController.shared.isPresented`（从任务页触发或背景隐藏主窗时可显式暂停）；
  5. `DebugLog.swift:178-183` 的 `pendingChange` 存在多线程数据竞争。
- **改法**：
  1. `PlayerWindowController.startWatchdog()` 改为 `#if DEBUG` 且仅在调试开关开启时启用（Release 构建完全不运行）；
  2. `PlaybackControlsView.revealControls()` 改为事件驱动单次延迟：仅当非 `busy` 时启动单个 `Task.sleep(autoHideSeconds)`，任何交互/状态进入 `busy` 时 `cancel()`，退出 `busy` 时重新安排，彻底消灭 500ms 轮询；
  3. `PlaybackController.checkHealth()`：
     - `avsync` 仅在 `boosted == true` 时才采样，且改为通过 `MPVEngine` 后台事件队列异步读取，不阻塞 `@MainActor`；
     - `cache-speed` 和 `eof-reached` 已在 `observed` 列表里通过事件推送，移除主线程同步 `engine?.int` / `engine?.flag` 调用；
     - 用户暂停且未缓冲时暂停 watchdog 循环（恢复播放时重启）；
  4. `TasksView` 轮询循环增加 `!PlayerWindowController.shared.isPresented` 判断；
  5. 将 `DebugLog.pendingChange` 收入 `lock` 内（原子判断+置位）。
- **涉及文件**：`Sources/HPlayer/PlayerWindow.swift`（`646-660`）、`Sources/HPlayer/PlaybackControlsView.swift`（`3530-3558`）、`Sources/HPlayer/PlaybackController.swift`（`2613-2716`）、`Sources/TasksView.swift`（`517`）、`Sources/Debug/DebugLog.swift`（`165-186`）
- **预期收益**：消除播放期间主线程与 mpv 锁的同步死等卡顿，消灭 10Hz / 2Hz 无效定时器唤醒，2 核容器能耗与掉帧率明显下降。
- **风险/验证方法**：确认断网/卡死自动重连（`noDataSeconds` 判定）在移除同步 `engine?.int("cache-speed")` 后仍准确触发（依靠 `cache-speed` 属性观察 + `LocalStreamProxy.isStreamHealthyOrRecovering` 快照即可）。

#### P1-4：面向 2 核 ARM 与低电量模式的 mpv 解码/渲染参数调优
- **问题**：
  1. `PlaybackController.engineOptions()` 未针对 2 核容器与低电量模式限制 `vd-lavc-threads`（软解回退时 FFmpeg 多线程与 UI/音频抢 2 核 CPU 导致界面卡死）和 `dither-depth`；
  2. iOS 18.5 上 `PlaybackControlsView` 多个顶底按钮和弹出层叠加 `.ultraThinMaterial` / `.thinMaterial` 实时模糊视频帧，GPU 持续合成开销大；
  3. 低电量模式（`ProcessInfo.processInfo.isLowPowerModeEnabled`）开启时仍默认允许 EDR 高亮 HDR 输出。
- **改法**：
  1. 在 `engineOptions()` 中结合 `RuntimeEnvironment.isContainer` 与 `ProcessInfo.processInfo.isLowPowerModeEnabled`：
     - 容器环境设 `("vd-lavc-threads", "2")`（原生保持 `0` 自动），保证软解回退时主线程与音频不饿死；
     - 容器或低电量模式设 `("dither-depth", "no")`、`("interpolation", "no")`、`("deband", "no")`，进一步压低 gpu-next 全屏着色器负载；
     - 监听 `NSProcessInfoPowerStateDidChange`：低电量开启且用户未手动锁死 HDR 时提示或自动将 `target-trc` 降为 `"srgb"` 降低屏幕 EDR 功耗（恢复非低电量自动还原）；
  2. 在 `RuntimeEnvironment.isContainer` 下，为控制栏常驻玻璃按钮（`GlassIconButton`）与 `HUD` 提供轻量半透明深色底（如 `Color.black.opacity(0.55)` + 细描边）替代逐帧模糊 `Material`，弹出菜单保留轻磨砂或单层降载，显著减轻控制栏可见时的 GPU 合成压力；
  3. 仅在 `DEBUG` 或用户主动开启诊断时打开 mpv `warn` 日志细节（或保持 `warn` 但在 `MPVEngine` 侧对每秒 >20 条重复日志节流，避免错误风暴灌爆主线程）。
- **涉及文件**：`Sources/HPlayer/PlaybackController.swift`（`499-560, 1988-2000`）、`Sources/HPlayer/PlaybackControlsView.swift`（`93-108, 4078-4105`）、`Sources/HPlayer/MPVEngine.swift`（`44, 435-485`）
- **预期收益**：2 核容器软解不卡死 UI、控制栏显示时 GPU 负载降低、长播发热量与耗电显著改善。
- **风险/验证方法**：验证硬解 4K HEVC/H.264、软解 10bit H.264/AV1、HDR10/HLG 片源色彩与帧率，确认无花屏、绿屏或音画漂移。

#### P1-5：收敛在线字幕默认外发请求 & 修正缺失字体查找
- **问题**：
  1. `OnlineSubtitlePrefs.autoMatchEnabled` 默认 `true`，每个无内嵌字幕的视频开播 450ms 后即自动并发访问迅雷、SubtitleCat、射手、OpenSubtitles + Cinemeta（4–5 个外网接口），在容器里消耗带宽/CPU/内存且有文件名隐私外泄风险；
  2. `SubtitleFontManager` 查找 `NotoSansSC-Regular.otf`，但 `Support/` 下并无该文件，导致每次预热/开播空转；
  3. `OnlineSubtitleCache` 在 `@MainActor` 同步做磁盘文件读写与目录枚举裁剪。
- **改法**：
  1. 将 `OnlineSubtitlePrefs.autoMatchEnabled` 默认值改为 **`false`**（用户可在字幕面板或设置页手动开启自动匹配，手动搜索功能完全保留）；
  2. `SubtitleFontManager`：若不随包打包 `NotoSansSC-Regular.otf`（~8–16 MB 会明显增大 IPA），则直接改为优先指定 iOS 系统自带中文字体 `"PingFang SC"`（mpv `sub-font="PingFang SC"`）并移除无效的字体复制目录扫描；若用户明确需要思源黑体再通过可选下载/打包接入；
  3. `OnlineSubtitleCache` 磁盘读写与 `trimOldFilesIfNeeded()` 移出 `@MainActor` 改为后台 `actor` 或 `DispatchQueue`。
- **涉及文件**：`Sources/HPlayer/OnlineSubtitleService.swift`（`16-19, 481-560, 854-950`）、`Sources/HPlayer/PlaybackController.swift`（`423, 461, 1690-1755`）
- **预期收益**：消除每个无字幕视频开播时的 4 路无效外网请求和磁盘主线程 I/O；修正中文字幕字体回退。
- **风险/验证方法**：验证手动搜索在线字幕、挂载 SRT/ASS、字幕时间同步偏移持久化仍正常工作；验证中文字幕无乱码/方块字。

#### P1-6：优化 `PlaybackGestureSurface` 触感预热与 iOS 18.5 交互细节
- **问题**：
  1. `PlaybackGestureSurface.swift:895` 的 `pan.onTouchDown = { PlayerHaptics.prepareForSeek() }` 导致每一次普通轻点屏幕都唤醒 `CHHapticEngine`（`hapticd` XPC）和 3 个 UIKit FeedbackGenerator；
  2. 竖屏播放页小窗高度有限，默认 `disableVerticalInPortrait = false` 且用户此前没有手势设置入口，竖屏小窗上下滑容易和下方简介/选集滚动互相误触；
  3. `PlaybackControlsView.swift:4193` 的 `ScreenBrightness` 兜底访问 `UIScreen.main`，且快速连续拖拽亮度时每帧同步写 `UIScreen.brightness`。
- **改法**：
  1. 移除 `pan.onTouchDown` 中的全局 CoreHaptics 启动，改为仅在 `PlaybackPanGestureRecognizer` 真正 `.began`（确认为 `.seek`）或 `ScrubberSlider.touchesBegan` 时调用 `PlayerHaptics.prepareForSeek()`；在 `RuntimeEnvironment.isContainer` 下可优先使用轻量 `UIImpactFeedbackGenerator` 或在手势结束 3 秒后调用 `cooldown()` 释放引擎；
  2. 接入 `PlaybackGestureSettingsView` 后，评估将 `disableVerticalInPortrait` 默认设为 `true`（或在手势页醒目提示），提升竖屏防误触；
  3. 对 `handlePan` 中的 `ScreenBrightness.screen.brightness` 做最小步进节流（变化 >= 0.01 才写入），并在窗口切换/后台返回时确保亮度准确还原。
- **涉及文件**：`Sources/HPlayer/PlaybackGestureSurface.swift`（`236-475, 895`）、`Sources/HPlayer/PlaybackControlsView.swift`（`3920-3935, 4193-4202`）、`Sources/HPlayer/PlaybackGesturePrefs.swift`（`280-305`）
- **预期收益**：单击显隐控制栏零 XPC 开销、零多余触感引擎唤醒；竖屏浏览更跟手；亮度拖动不卡主线程。
- **风险/验证方法**：真机验证横滑 seek 刻度震动、双击步进震动、长按上滑锁定/下滑解锁、双指捏合适应/填充全套手势。

---

### P2 — 结构收敛、死代码清理与编译/包体优化

#### P2-1：清理 `HPlayerCompat.swift` 与移植遗留死文件（瘦身 ~2,000+ 行）
- **问题**：移植 HPlayer 时整批拷入了仅服务原 HPlayer 首页/动漫/弹幕/投屏的空壳类型与未引用文件，拖慢 Swift 编译并增加维护心智负担。
- **改法**：
  1. **直接删除 0 引用文件**：
     - `Sources/HPlayer/Components.swift`（167 行，0 引用）
     - `Sources/HPlayer/ScrollEffects.swift`（80 行，0 引用）
     - `ci/patch_aether.py`（旧 AetherEngine 补丁，不再使用）
  2. **大幅裁剪 `Sources/HPlayer/HPlayerCompat.swift`（359 行 → ~80 行或内联后删文件）**：
     - 删除 `InterfacePreview`、`PlaybackFrameStore`（同步移除 `PlaybackController.captureResumeFrame` 无用调用）、全部 `Cast*`/`DLNADiscovery`/`AirPlayCastController`、全部 `Danmaku*`/`Anime*`/`SocialComposer*`/`PlayerInfoTab`、`DirectorySelectionToolbar`/`DirectoryToolbar`；
     - 将仍在使用的 `Direct115Client` 并入 `API115.swift`，`NetworkErrorFormatter` 与 `AVCatalogCode`/`MediaNameParser` 分别移入 `PlaybackController.swift` / `OnlineSubtitleService.swift`；
  3. **裁剪 `Theme.swift` 与 `DesignComponents.swift`**：
     - `Theme.swift` 删除未使用的 `AppearanceMode`、`AppearanceController`、`RootNavigationBarState`、`RootNavigationBarHost`（~320 行）；
     - `DesignComponents.swift` 仅保留被 `EpisodeShelfView` / `PlaybackGestureSettingsView` 引用的 `SelectionPill`、`VerticalHitArea`、`SettingRow`、`SettingsSection`、`PrimaryActionStyle`、`SecondaryActionStyle`，删除其余未用视图（~550 行）；
  4. **清理旧播放页孤儿代码**：删除 `Sources/PlaybackPlaylist.swift:403-481` 未用的 `PlaylistTransportControls`、删除 `Sources/PlaybackHistory.swift:438-535` 未用的 `SleepTimerController`（或复用其逻辑替换 `PlaybackControlsView` 私有 `SleepTimer`）。
- **涉及文件**：`Sources/HPlayer/HPlayerCompat.swift`、`Components.swift`、`ScrollEffects.swift`、`DesignComponents.swift`、`Theme.swift`、`PlaybackControlsView.swift`、`PlaybackController.swift`、`PlaybackPlaylist.swift`、`PlaybackHistory.swift`、`ci/patch_aether.py`
- **预期收益**：净减少 **2,000+ 行**冗余 Swift 代码，缩短 xtool / Xcode 增量与全量编译时间，降低类型检查超时风险，消除误调空壳类型的隐患。
- **风险/验证方法**：纯静态清理；每次删改后执行 `xtool dev build` / `xcodebuild` 与全套 `Tests/*/run.sh` 确保零编译警告/错误。

#### P2-2：拆分 4,396 行巨型 `PlaybackControlsView.swift` 并优化编译配置
- **问题**：
  1. `PlaybackControlsView.swift` 单文件 4,396 行、结构体包含 40+ `@State` 属性，不仅 SwiftUI Diff 粒度粗，而且极易触发 Xcode 26.x / Swift 6 类型检查超时；
  2. `Package.resolved` 仍锁着旧的 `AetherEngine` / `FFmpegBuild` / `LibDovi` / `SMBClient`；
  3. `Package.swift` `linkerSettings` 链接了 `CoreLocation`、`OpenGLES`、`CoreTelephony` 等潜在多余 framework（部分可能为 MPVKit 静态库隐式依赖，需逐项核验）；
  4. `.github/workflows/build-ipa.yml` 仍保留调用 `ci/patch_aether.py` 的步骤。
- **改法**：
  1. 按职责与刷新频率将 `PlaybackControlsView.swift` 拆分为 5 个文件：
     - `PlayerControlsShell.swift`（外层容器、状态协调、横竖屏布局）
     - `PlayerTimelineBar.swift`（高频时间文字 + `PlayerScrubber` + 局部观察 `PlaybackTimelineState`）
     - `PlayerPopovers.swift`（倍速 / 字幕音轨 / 在线字幕 / 画面比例 / 更多 / 选集弹出层）
     - `PlayerPortraitInfoView.swift`（竖屏片名 / 快捷栏 / `UnifiedEpisodeShelf` / 文件信息）
     - `PlayerGestureHUDHost.swift`（拖拽亮度/音量/进度/双击/倍速胶囊 HUD，隔离 60–120Hz 拖拽刷新）
  2. 重新生成 `Package.resolved` 对齐 `BigInt + MPVKit`；清理 `.github/workflows/build-ipa.yml` 中过时的 `patch_aether.py` 步骤；
  3. 逐项验证 `Package.swift` 中 `CoreLocation`、`OpenGLES` 等非必要 framework 链接（在 xtool Release 链接无未定义符号前提下移除），减少容器 dyld 镜像映射时间；核实 Release 构建启用 `-O` + Whole Module Optimization + symbol strip。
- **涉及文件**：`Sources/HPlayer/PlaybackControlsView.swift`、`Package.swift`、`Package.resolved`、`project.yml`、`.github/workflows/build-ipa.yml`
- **预期收益**：编译速度与可维护性大幅提升；进一步压低容器 dyld 冷启动耗时与二进制体积。
- **风险/验证方法**：framework 精简务必通过 `xtool dev build -c release --ipa` 完整链接检验，切勿盲删 MPVKit/FFmpeg 静态库实际引用的系统库（如 `AudioToolbox`/`VideoToolbox`/`Accelerate`/`Metal`/`CoreMedia` 等必须保留）。

#### P2-3：外围模块细节优化（`PlaybackHistoryStore` 写入防抖与 `DirectoryCache`）
- **问题**：
  1. `PlaybackHistoryStore.record()`（`Sources/PlaybackHistory.swift:262-355`）每次保存同时执行两次 `JSONEncoder().encode` + `UserDefaults.set`（`entries` + `legacyPositions`），且在播放期间每 10 秒写一次；
  2. `BrowserList.visibleItems`（`Sources/BrowserView.swift:753-761`）为计算属性，在 `body` 多个地方被重复读取（`directoryRows`、`directoryHeader`、`listingSummaryText`、`selectionToolbarItem`、`batchBar`），每次视图刷新都会重复执行 `filter` + `FileSorter.sorted`！
- **改法**：
  1. `PlaybackHistoryStore` 仅在 `legacyPositions` 真的存在历史遗留项需要兼容时写入，或与 `entries` 合并节流持久化；
  2. `BrowserList` 在 `body` 顶层求值一次 `let visible = visibleItems` 下传，或缓存排序/筛选结果（仅当 `listing.items` / `filter` / `sortMode` / `searchActive` 变化时重算）。
- **涉及文件**：`Sources/PlaybackHistory.swift`（`262-355`）、`Sources/BrowserView.swift`（`270-360, 753-761`）
- **预期收益**：目录大列表（150–500 项）滚动、多选勾选时的主线程 diff 耗时降低 60%+；减少容器 `UserDefaults` 磁盘写入频次。
- **风险/验证方法**：运行 `Tests/directory_cache/run.sh` 验证排序与缓存语义；真机多选 100+ 项列表勾选流畅不掉帧。

---

## 三、建议的执行批次与并行依赖

建议分为 **4 个批次（Wave 0 → Wave 3）** 渐进合入，每个批次独立可编译、可真机验证，避免一次性大爆炸重构难以回归定位：

```mermaid
flowchart LR
    W0["Wave 0: 止血修复<br/>(崩溃/换链/反射/内存漏清)"]
    W1A["Wave 1A: 状态隔离<br/>(P0-3 拆高频状态 + P0-5 合并监控)"]
    W1B["Wave 1B: 操作逻辑对齐<br/>(P0-6 设置/连播/跳过 + P0-7 方向/边缘手势)"]
    W1C["Wave 1C: 启动与容器资源<br/>(P1-1 按需预热 + P1-2 脚本资源化 + P1-5 字幕默认)"]
    W2A["Wave 2A: 内核与定时器<br/>(P1-3 去轮询/主线程锁 + P1-4 mpv/GPU 调优 + P1-6 手势触感)"]
    W2B["Wave 2B: 死代码清理<br/>(P2-1 HPlayerCompat/死文件)"]
    W3["Wave 3: 结构拆分与构建收敛<br/>(P2-2 拆 PlaybackControlsView + P2-3 列表缓存 + 构建/链接收口)"]

    W0 --> W1A
    W0 --> W1B
    W0 --> W1C
    W1A --> W2A
    W1B --> W2B
    W2A --> W3
    W2B --> W3
    W1C --> W3
```

### 批次排期明细

| 批次 | 包含项 | 并行策略 | 前置依赖 | 阶段交付里程碑 |
| :--- | :--- | :--- | :--- | :--- |
| **Wave 0（紧急止血，建议先合）** | `P0-1`（115 换链/重试/Cookie）、`P0-2`（截图权限/隐投屏/隐空画质）、`P0-3a`（`HPIcon` 显式传 `size:` 止血 Mirror 反射）、`P0-4`（`LocalStreamProxy` 内存上限 + 内存警告清 `blockCache` + 容器禁无条件 4K PiP 抓帧） | 4 项修改文件几乎无交集，**可完全并行开发** | 无 | 消除真机闪退、修复 403 自动重连失效、立竿见影压低 OOM 风险与主线程反射 |
| **Wave 1A（高频重算与监控治理）** | `P0-3b`（拆 `PlaybackTimelineState`、`LocalPlayerView` 缓存 `items`、`PlayerVideoSurface` 去 `@ObservedObject`）、`P0-5`（合并 `PlayerDeviceStatusMonitor`） | 与 Wave 1B、1C **可并行**（1A 改 `PlaybackController`/`PlayerStatusClock`/`LocalPlayerView`，注意与 1B 在 `LocalPlayerView` 约定接口边界） | Wave 0 | 播放态 CPU 占用与发热量明显下降，显隐控制栏零卡顿 |
| **Wave 1B（操作逻辑收口）** | `P0-6`（`SettingsView` 对齐 + 接入 `PlaybackGestureSettingsView` + 统一 `PlaybackPlayMode` + 修跳过片头/片尾与回拖保存）、`P0-7`（删 `PlayerOrientation` + 修 `.defersSystemGestures(.bottom)` + `effectiveGeometry`） | 与 Wave 1C **完全并行**；与 Wave 1A 协同合入 `LocalPlayerView` | Wave 0 | 设置项 100% 生效、5 种播放模式正常、横屏手势与退出动效稳定 |
| **Wave 1C（启动与外围减负）** | `P1-1`（`PlayerWarmup` 改点击视频时并发预热）、`P1-2`（`WebUserScriptsBuiltin` 移出代码与 `UserDefaults` + `WKWebView` 惰性化）、`P1-5`（在线字幕默认关闭自动匹配 + 字体改为 `PingFang SC` + 缓存离主线程） | 3 项互相独立，且与 Wave 1A/1B **完全并行** | 无（可在 Wave 0 后立即启动） | 冷启动首屏大幅提速，`UserDefaults` 瘦身，无多余外网请求 |
| **Wave 2A（内核、定时器与 GPU 深度调优）** | `P1-3`（去 10Hz watchdog / 500ms 轮询 / 主线程同步 `mpv_get_property`）、`P1-4`（2 核软解线程上限 + 低电量 SDR + 容器轻量控制栏底色）、`P1-6`（延后 CoreHaptics 预热 + 亮度节流） | 依赖 Wave 1A 拆完高频状态后推进 | Wave 1A | 2 核容器长播 4K 不烫不掉帧，弱网/软解 UI 仍顺滑 |
| **Wave 2B（死代码与占位清理）** | `P2-1`（清理 `HPlayerCompat.swift` 空壳类型、删 `Components.swift`/`ScrollEffects.swift`/`ci/patch_aether.py`、裁剪 `Theme.swift`/`DesignComponents.swift`） | 与 Wave 2A 基本并行（仅在 `PlaybackControlsView` 协调合入） | Wave 1B（确认不再依赖旧占位与旧控件） | 源码净减 2,000+ 行，无空壳死代码 |
| **Wave 3（拆分大文件与构建收口）** | `P2-2`（拆 `PlaybackControlsView.swift`、刷新 `Package.resolved`、清理 `build-ipa.yml` 与多余 framework 链接）、`P2-3`（`BrowserList` 缓存 `visibleItems`、`PlaybackHistoryStore` 写合并） | 放最后做，避免提前大拆分制造大量 merge conflict | Wave 1C + Wave 2A + Wave 2B | 代码结构清晰、构建最快、达到发版状态 |

---

## 四、发布前验收清单

### 1. 构建与产物检查
- [ ] **xtool 交叉编译**：`xtool dev build -c release --ipa` 零错误、无新增 Swift 并发/弃用警告；验证 `.ipa` 内包含 `HPlayerIcons.ttf` 与（若启用资源化的）内置油猴脚本资源文件。
- [ ] **Xcode 备用构建**：`xcodegen generate && xcodebuild ... Release` 编译通过（确认 `project.yml` 已同步 `HPlayerIcons.ttf`、`UIAppFonts`、`NSPhotoLibraryAddUsageDescription`，无 `patch_aether.py` 残余报错）。
- [ ] **依赖锁与签名**：`Package.resolved` 仅含 `BigInt` 与 `MPVKit`（无 `AetherEngine` 残留）；pre-ad-hoc 签名流程正常，Gnoix / LiveContainer 导入免重签可启动。

### 2. Gnoix 容器安装、冷启动与首屏
- [ ] **冷启动速度**：Gnoix 内冷启动进入云盘首页，无 2.5s 后的突然卡顿（确认 `PlayerWarmup` 未在首页误触发、`WebUserScriptsStore` 与 `WKWebView` 未在 Tab 0 初始化）。
- [ ] **用户脚本迁移**：升级覆盖安装后切到「网页」Tab，验证原有内置 SHub 脚本、手动添加的镜像域名、启用开关和 `GM` 存储均完整保留；检查 `UserDefaults` plist 体积 < 50 KB。
- [ ] **主目录大列表**：打开 150+ 文件目录，切换排序/筛选、进入多选快速勾选 30 项无掉帧。

### 3. 播放、115 直链与自动重连
- [ ] **首帧与起播**：点开 1080P / 4K HEVC / 4K HDR 原画，记录从点击到出画耗时；确认直链解析与 `PlayerWarmup` 并发后无额外等待。
- [ ] **403 / 弱网换链验证**：在播放后 **5 分钟内** 模拟链路失效或主动切节点（断网 10s 恢复 / 触发 403），检查诊断日志中 `LocalStreamProxy` 确实发起了新的 `proapi.115.com` 直链请求（未命中 `DirectLinkCache` 返回旧 URL）并从断点续传。
- [ ] **首集重试与 Cookie 更新**：首集加载失败点「重试」确认重新请求直链；在设置页导入新 Cookie 后继续播放/换链，确认使用新 Cookie。
- [ ] **硬解 / 软解切换**：播放中切换「硬解码 ↔ 软解码」，确认断点保持、声音画面正常，且切后仍保留 `streamRefresher` 能力；验证软解 1080P/4K 时 2 核容器 UI 按钮仍可响应不卡死。
- [ ] **截图权限**：横/竖屏点击截图，首次弹出相册添加权限框，允许后图片成功写入相册且不闪退。

### 4. 横竖屏窗口、手势与 iOS 18.5 兼容
- [ ] **独立窗转屏与退出**：云盘点视频默认横屏淡入（无先露竖屏闪一帧）；横屏点关闭切黑回竖屏，状态栏和主页面平滑淡入；关闭后 0.2s 内立刻点开另一视频，无黑屏卡死、无全局动画失效。
- [ ] **横竖屏互切**：横屏点右下按钮切竖屏小窗（查看简介、选集、文件信息正常，浅色/深色外观正确）→ 再点横屏恢复全屏。
- [ ] **iOS 18.5 边缘手势**：横屏顶边**一次下拉**即可拉出控制中心/通知中心；底边横滑快进快退不被系统回桌面截断。
- [ ] **全套手势回归**：
  - 单击显隐控制栏（连续点击 20 次无卡顿、状态行时间/网络/电量正常）；
  - 分区双击左退/中停/右进（连续双击累加秒数）；在「设置 → 播放手势」关闭双击后单击零延迟；
  - 横滑快进/快退 + 下滑取消跳转；左竖滑亮度 / 右竖滑系统音量（不弹系统自带音量大浮层）；退出播放后屏幕亮度正确还原；
  - 长按临时倍速 + 上滑锁定（锁定后隐藏悬浮条）+ 再次长按下滑取消；
  - 双指捏合适应/填充切换；锁屏按钮生效。

### 5. 切集、播放历史、续播与跳过片头片尾
- [ ] **5 种播放模式**：在设置页及选集面板分别验证「关闭自动连播」「顺序播放」「列表循环」「单集循环」「随机播放」，确认播完一集后的行为与设置完全一致，且不会越过当前目录已加载列表/搜索结果范围。
- [ ] **手动切集与快速连点**：横屏选集面板与竖屏 `UnifiedEpisodeShelf` 快速连点切换 3–5 集，无串集、无旧集声音残留、无进度串写到新集。
- [ ] **续播与跳过片头/片尾**：
  - 无历史 + 跳过片头 30s → 提示「已跳过片头 30 秒」而非「继续播放」；
  - 有历史（如看到 05:00）+ 开启断点续播 → 优先从 05:00 继续并提示「从 05:00 继续播放」；
  - 手动往回拖进度到 01:00 后等待 12 秒强杀 App，重新打开能从 ~01:00 续播；
  - 开启跳过片尾 30s + 顺序连播 → 到片尾自动切下一集；开启「定时关闭：本集结束」+ 跳过片尾 → 到点暂停不连播；回拖到片尾前再次播到片尾能重新触发跳过。
- [ ] **在线字幕与无死入口**：确认顶栏无投屏死按钮、无多画质时无多余 `HD` 按钮；默认打开无字幕视频不自动外发 4 路字幕请求；手动搜索在线字幕、挂载、时间偏移微调正常。

### 6. 内存、CPU 与发热基准（Gnoix 真机实测）
- [ ] **纯浏览首页内存**：冷启动停留云盘首页 30s，常驻内存相较改造前下降 >= 20 MiB，CPU 归零（< 2%）。
- [ ] **4K 硬解长播指标**：连续播放 4K 原画 20 分钟 + 多次 seek + 连续切 3 集：
  - 主线程 CPU 占用（控制栏隐藏时）稳定在低位，无周期性 4–8Hz 重算尖峰；
  - 进程物理内存峰值受控（无 37 MiB 起播尖峰、无 48 MiB 代理缓存堆积），无 Jetsam 闪退；
  - 关闭播放器返回云盘 5 秒后，内存显著回落（`blockCache` / `MPVEngine` 正确释放）。
- [ ] **后台与任务轮询**：播放期间不触发后台任务列表无意义轮询；退到后台再回前台，画面恢复正常不黑屏、`LocalStreamProxy` 端口自检正常。

### 7. 自动化回归测试
- [ ] 运行现有全部纯逻辑测试套件并全部通过：
  - `bash Tests/directory_cache/run.sh`
  - `bash Tests/playlist_logic/run.sh`
  - `bash Tests/task_logic/run.sh`
  - `python3 ci/tests/download_submission/run_oracle_tests.py`
- [ ] 为新增核心逻辑补充纯逻辑回归断言：`DirectLinkCache` bypass/invalidate、`StartReason` 区分续播/跳片头、`PlaybackPlayMode` 结束行为决策、`StreamBlockCache` 内存警告清理。
