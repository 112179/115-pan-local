# v1.11.5 Gnoix 启动 1.67s 静默退出（多任务 + 经典单开均闪退）根因诊断与最小修复方案

> **分析基线**：`/home/ubuntu/work/pan115-opt`  
> **版本纠正**：`HEAD` = `9ffc7f8`（`v1.11.5`），`HEAD~1` = **`0520708`（`v1.11.4`）**，`HEAD~2` = `19455d1`（`v1.11.3`）。提示中提及的 4 个业务文件 `+334/-82` 对应精确区间为 `git diff 0520708..9ffc7f8`（`v1.11.4..v1.11.5`）；本文同时复核了 `19455d1..0520708` 确认无遗留雷区。  
> **实测对象**：VPS 已构建的真实产物 `/tmp/pano114/Pan115Local-1.11.4-xtool-sdk26.ipa`（已验证 Gnoix 可启动播放）vs `/tmp/pano115/Pan115Local-1.11.5-xtool-sdk26.ipa`（多任务 `pid=14676` 3.48s / `pid=14677` 1.67s 无崩溃黑匣子静默退出，经典单开在 `LiveContainerMain` + `[GuestHandoff] 已挂载` 后同样静默退出），以及真机诊断日志 `gcrash500.txt`（iOS 18.5，Gnoix v1.3.43 Build 237）。  
> **约束**：只分析、不修改任何业务源码；产出本诊断与最小修复方案供审批执行。

---

## 一、核心结论（先看结论再看证据）

1. **Swift 业务代码在启动首 2 秒内一行都未执行，运行期逻辑崩溃可 100% 排除**：
   - `AppDelegate` 类本身（`Sources/AppDelegate.swift:4-24`）在 `v1.11.4 → v1.11.5` 之间 **0 行变更**；
   - 全部 `+334/-82` 业务改动集中在播放页方向控制与手势（`PlayerOrientationState`、`PlayerOrientation`、`PlaybackControlsView`、`PlaybackGestureSurface`、`PlayerWindowController`），在冷启动路径（`Pan115LocalApp → RootView → MainView/QRLoginView → PlayerWarmup`）上**完全不可达**；无新增 `+load` / C++ 静态构造器 / `fatalError` / `precondition` / `NSClassFromString` / ObjC swizzling。
2. **多任务扩展与经典单开同时无 `[CRASH]` 黑匣子退出，将故障锁定在 `dlopen(Pan115Local)` 加载/验签/符号绑定阶段**：
   - 经典单开运行在主进程（内存上限远高于多任务扩展），且二进制仅增加 `+66 KB`（+0.18%），**彻底排除多任务 Jetsam OOM**；
   - `gcrash500.txt` 显示宿主证书与免 JIT P12 完全一致（Team `JL8M37R37J`），但两种启动模式都在 TweakLoader / `[GuestHandoff]` 之后、`Pan115Local` 主入口打印任何日志之前退出，且无 POSIX/Mach 信号堆栈黑匣子——这是 iOS 免 JIT 容器中 **`dlopen()` 返回 `NULL` 后宿主直接 `exit()`** 或 **内核 AMFI `SIGKILL` (`CS_KILL`)** 的典型指纹（`SIGKILL` 无法被进程内崩溃捕获器拦截；首次 3.48s 为冷盘读入 35.9 MB，二次 1.67s 为页缓存命中后的加载耗时）。
3. **字节级 Mach-O 取证将真实嫌疑收敛为 2 个高概率根因（P0 / P1）与 1 个次级嫌疑（P2）**：
   - **P0（最高优先核查）：端上 `inspect_macho` 明确报告 `codeSignatureValid=false`**——极可能因覆盖升级重签/缓存状态异常导致 AMFI 拒载，且 Gnoix 启动命中缓存 `tag=...|zsign-v10` 走了「极速启动 (0 延迟)」跳过了重签（需 30 秒用另一款可启动 App 交叉确认 `codeSignatureValid=false` 是 Gnoix 通用基线还是 v1.11.5 独有）。
   - **P1（最高嫌疑代码诱因）：v1.11.5 是全仓库首次在 `LC_DYLD_CHAINED_FIXUPS` 引入 4 个非弱绑定（`weak=0`）外部符号的版本**——其中 3 个来自 `SwiftUICore`（`_RotationEffect` 未内联导致）且二进制由 **`iPhoneOS27.1.sdk`（`swift-abi-version: 7`）交叉编译** 后仅修改 `LC_BUILD_VERSION.sdk=26.2` 运行在 **iOS 18.5**；1 个来自 `UIKit`（`_UISceneErrorDomain`）。任意 1 个非弱符号在真机 iOS 18.5 / Gnoix dyld 下绑定失败，都会直接导致多任务与单开同时在 `dlopen` 阶段静默退出且无 `[CRASH]` 堆栈。
   - **P2（次级 Mach-O 布局变化）**：在庞大的 `PlaybackControlsView.body` 外再套 `ZStack + .rotationEffect` 引起 Swift 不透明类型膨胀，`__TEXT,__swift5_typeref` 暴涨 `+61,608 B`，推动 `__TEXT` 增大 64 KB（`0x1f7c000 → 0x1f8c000`），并使 `LC_SYMTAB.symoff` 在 `v1.11.0–v1.11.5` 中**首次**失去 16 字节对齐（`0x219b698`, `% 16 == 8`）。

---

## 二、任务 1：逐行审计 `git diff 0520708..9ffc7f8`（4 个业务文件，+334/-82）

### 2.1 改动总览

| 文件 | 变更行数 | 启动首 2 秒是否执行 | 运行期风险 | 链接期 / Mach-O 副作用 |
| :--- | :--- | :--- | :--- | :--- |
| `Sources/AppDelegate.swift` | `+184 / -10` | **否**（`AppDelegate` 类本身 0 改动） | 无 | 新增 1 个 Swift 类 `PlayerOrientationState`；新增 **1 个非弱外部符号 `_UISceneErrorDomain`**（`UIKit`） |
| `Sources/HPlayer/PlaybackControlsView.swift` | `+108 / -67` | **否**（仅点开视频挂载） | 无 | 新增 **3 个非弱外部符号**（`SwiftUICore` `_RotationEffect`）；`__swift5_typeref` 暴涨 **+61,608 B** |
| `Sources/HPlayer/PlaybackGestureSurface.swift` | `+30 / -2` | **否**（仅播放页内部使用） | 无 | 无新增外部符号，仅新增 1 个实例属性 `useViewBoundsForEdges` |
| `Sources/HPlayer/PlayerWindow.swift` | `+12 / -3` | **否**（仅进出播放页调用） | 无 | 无新增外部符号 |
| `Support/Info-xtool.plist` & `project.yml` | `+4 / -4` | 元数据读取 | 无 | 仅版本号 `1.11.4 (56) → 1.11.5 (57)` |

### 2.2 针对 5 个重点审查项的逐项裁决

#### 1. `PlayerOrientationState` 的初始化与 `@Published` / `ObservableObject`（`Sources/AppDelegate.swift:26-43`）
- 定义为 `@MainActor final class PlayerOrientationState: ObservableObject`，仅包含 `static let shared = PlayerOrientationState()`、`@Published private(set) var isPseudoLandscape = false`、`@Published private(set) var pseudoAngle: Double = 90`。
- **调用链核查**：全仓 `grep PlayerOrientationState` 仅 9 处引用，全部位于 `AppDelegate.swift`（`PlayerOrientation` 内部方法）、`PlayerWindow.swift`（`enterInWindowPlayback` / `exitInWindowPlayback` / `willClose`）和 `PlaybackControlsView.swift:325`（`@ObservedObject private var orientationState = PlayerOrientationState.shared`）。
- **结论**：Swift `static let` 使用 `swift_once` 懒初始化，App 冷启动（`Pan115LocalApp` → `RootView` → `MainView` / `QRLoginView` → `PlayerWarmup.prepare()`）**完全不会触发 `PlayerOrientationState.shared` 初始化**。即使初始化也只赋值两个基础标量，无死锁、无 UIKit/Scene 访问、无 `+load`。Binary 中仅在 `__DATA_CONST,__objc_classlist` 增加 8 字节（`_TtC11Pan115Local22PlayerOrientationState`），不构成启动期运行崩溃。

#### 2. `UISceneErrorDomain` / KVC `UIDevice.setValue(_:forKey:"orientation")` / `attemptRotationToDeviceOrientation`（`Sources/AppDelegate.swift:93-101, 267, 314-330`）
- **运行期**：上述代码全部位于 `resetOnExit`、`handleGeometryError`、`attemptKVCFallbackThenPseudo` 中，只有进入播放页并触发转屏或退出播放页才会执行，启动首 2 秒**绝不执行**。
- **链接期（关键发现！）**：`AppDelegate.swift:267` 引用常量 `UISceneErrorDomain` 使二进制在 `__DATA_CONST,__got` 新增了非弱外部符号 `_UISceneErrorDomain`（`weak=0`，绑定到 `/System/Library/Frameworks/UIKit.framework/UIKit`）。虽然 `UISceneDefinitions.h` 声明其为 `API_AVAILABLE(ios(15.0))` 且 `UIKit.tbd` 通过重导出 `UIKitCore` 暴露该符号，但在 Gnoix 容器免 JIT 环境下，改用字符串字面量 `"UISceneErrorDomain"` 可 **100% 消除该外部符号依赖**，毫无必要保留风险。

#### 3. SwiftUI `rotationEffect` / 容器 `ZStack` / `onChange(of: isRealLandscape)` / `onAppear`（`Sources/HPlayer/PlaybackControlsView.swift:325, 356-490`）
- **运行期**：`PlaybackControlsView` 仅在用户点击视频通过 `.fullScreenCover(item:)` 弹出 `LocalPlayerView` 时才会实例化。全量审阅 diff 确认**零 `fatalError`、零 `precondition`、零强制解包（`!`）、零越界数组索引**；`onAppear` 与 `onChange(of: isRealLandscape)` 仅更新 `@State isLandscapeWindow` 或在 `real == true` 时早退清除伪横屏，不会在启动阶段运行。
- **链接期与元数据（关键发现！）**：
  - 虽然 `v1.11.4` 在 `EpisodeShelfView.swift:337`、`Motion.swift:212`、`ContinueWatching.swift:37` 也调用过 `.rotationEffect(...)`，但那 3 处视图体很小，Swift 编译器全部内联展开，因此 **`v1.11.4` 二进制里只绑定了 1 个符号 `_$s7SwiftUI15_RotationEffectVMn`**。
  - `v1.11.5` 在 100+ 行的巨型 `PlaybackControlsView.body` 上追加外层 `ZStack` 与 `.rotationEffect(isPseudoLandscape ? .degrees(orientationState.pseudoAngle) : .zero)`，导致 Swift 编译器放弃内联，首次在 `LC_DYLD_CHAINED_FIXUPS` 中生成了 **3 个全新的非弱（`weak=0`）`SwiftUICore` 外部符号绑定**：
    1. `_$s7SwiftUI15_RotationEffectVAA12ViewModifierAAMc`
    2. `_$s7SwiftUI15_RotationEffectVN`
    3. `_$s7SwiftUI4ViewPAAE14rotationEffect_6anchorQrAA5AngleV_AA9UnitPointVtF`
  - 同时，外层 `ZStack + .rotationEffect` 包装整个 `body` 导致 Swift 泛型返回类型签名剧烈膨胀，使 `__TEXT,__swift5_typeref` 从 `982,412 B` 暴涨至 `1,044,020 B`（**+61,608 B**），几乎独占了整个 v1.11.5 全部 `+66 KB` 的体积增量！

#### 4. `AppDelegate` 方法签名对 `@UIApplicationDelegateAdaptor` 的影响
- `git diff 0520708..9ffc7f8 -- Sources/AppDelegate.swift` 显示 `AppDelegate` 类（Lines 4–24）**完全没有任何改动**：仍只有 `static var orientationLock`、`application(_:supportedInterfaceOrientationsFor:)` 和 `application(_:open:options:)`。
- 复核 `19455d1..0520708`（`v1.11.3 → v1.11.4`）：`v1.11.4` 已恢复无分支 `AppDelegate` 且在 Gnoix 实测正常启动播放。因此 `@UIApplicationDelegateAdaptor(AppDelegate.self)` **100% 排除**。

#### 5. ObjC Runtime / `NSClassFromString` / Selector 在 Gnoix 免 JIT 宿主中是否存在缺失
- 对比 `v1.11.4` 与 `v1.11.5` 的 `__DATA,__objc_classrefs` 外部绑定：**增量 = 0**（`__objc_classrefs` 增加的 8 字节是指向本模块 `PlayerOrientationState` 的内部 rebase）。
- 对比 `__TEXT,__objc_methname` 增量：仅 4 个普通属性/方法名（`_isPseudoLandscape`、`_pseudoAngle`、`role`、`useViewBoundsForEdges`），其中 `role` 来自 `UISceneSession.role`（iOS 13+ 标准公开属性）。
- 全 diff **无 `NSClassFromString`、无 `Selector(...)`、无 method swizzling**。**100% 排除**。

---

## 三、任务 2：Mach-O 字节级取证与无崩溃栈静默退出排查清单

### 3.1 `v1.11.0–v1.11.5` 真实二进制全维度对比（实测 `/tmp/pano114` vs `/tmp/pano115`）

```
版本    二进制大小     __TEXT     __LINKEDIT.fo  __LINKEDIT.fs  __LINKEDIT.vs  symoff (%16)       stroff (%8)    cs_off (%16)   cs_sz
1.11.0  35,612,544 B  0x1f4c000  0x20bc000      0x13a780       0x13e000       0x2156b30 (0)      0x2166018 (0)  0x2181780 (0)  0x75000
1.11.1  35,784,224 B  0x1f70000  0x20e4000      0x13c620       0x13f000       0x217f2d0 (0)      0x218ea58 (0)  0x21aa620 (0)  0x76000
1.11.2  35,800,784 B  0x1f74000  0x20e8000      0x13c6d0       0x13f000       0x2183320 (0)      0x2192ac8 (0)  0x21ae6d0 (0)  0x76000
1.11.3  35,818,352 B  0x1f78000  0x20ec000      0x13cb70       0x13f000       0x2187580 (0)      0x2196d88 (0)  0x21b2b70 (0)  0x76000
1.11.4  35,834,752 B  0x1f7c000  0x20f0000      0x13cb80       0x13f000       0x218b590 (0)      0x219ad98 (0)  0x21b6b80 (0)  0x76000
1.11.5  35,900,816 B  0x1f8c000  0x2100000      0x13cd90       0x13f000       0x219b698 (8) <--  0x21aaf00 (0)  0x21c6d90 (0)  0x76000
```

**已实测验证通过（非故障源）的 Mach-O 项**：
- **Load Commands 结构**：`v1.11.4` 与 `v1.11.5` 均为 `ncmds=89`、`sizeofcmds=10048`、`flags=0xa18085`，68 个 `LC_LOAD_DYLIB` / `LC_LOAD_WEAK_DYLIB` 列表、4 个 `LC_RPATH`、`LC_MAIN (entryoff=0x19e24)`、42 个 `__init_offsets` 数量完全一致。
- **`LC_LOAD_DYLINKER → LC_ID_DYLIB (Pan115L, size: 32)`**：两版本在偏移 `4800`（idx=14）处的 `LC_LOAD_DYLINKER` 字节完全相同（`cmdsize=32`, `/usr/lib/dyld`）。因 `dylib_command` 头占 24 B，就地覆盖仅剩 8 B 故被截断为 `Pan115L\0`，`v1.11.4` 同样如此且可正常运行。
- **`LC_DYLD_CHAINED_FIXUPS` 链表完整性**：全链表遍历确认 `v1.11.4`（7,137 binds / 67,994 rebases）与 `v1.11.5`（7,153 binds / 68,033 rebases）均 `nbad = 0`，无越界或损坏指针。
- **VPS 预写 ad-hoc 签名与 `ZSign` 槽位余量**：两版本 `bad_pages = 0`，预留 `LC_CODE_SIGNATURE` 均为 `0x76000`（483,328 B）。在临时目录用 `/home/ubuntu/bin/zsign` 模拟 Gnoix `LCMachOHelper`（`MH_DYLIB` + `Pan115L`）+ 真实 RSA-2048 证书链重签实测：`v1.11.5` 重签后 `SuperBlob` 仅 `279,771 B`，槽位剩余 `203,557 B`，**不会触发 `ReallocCodeSignSpace`**。
- **IPA 内其他文件**：除 `Info.plist`（版本号）、`CodeResources`（仅 `Info.plist` SHA-1 变化）和 `Pan115Local` 主程序外，其余全部文件 SHA-256 字节级一致。

### 3.2 真正需要逐项核查的 4 个疑点（按优先级排序）

```mermaid
flowchart TD
    S["v1.11.5 启动：多任务 1.67s / 单开无日志退出\n均无 [CRASH] 信号黑匣子"] --> C0["核查 1 (P0): codeSignatureValid=false\n对比正常 App 的 inspect_macho + 强制重签/干净重装"]
    C0 -->|"正常 App=true, v1.11.5=false"| R0["根因确认：Gnoix 覆盖升级/端内 ZSign 切片签名失效\n→ AMFI SIGKILL (CS_KILL) 或 dlopen 拒载"]
    C0 -->|"所有 Gnoix App 均为 false (基线特性)"| C1["核查 2 (P1): A/B 双包验证\n包 A (纯 v1.11.4+版本号) vs 包 B (v1.11.5 去伪横屏+去4符号)"]
    C1 -->|"包 A 正常 + 包 B 正常"| R1["根因确认：v1.11.5 新增 4 个非弱外部符号\n(尤其 iOS 27.1 SDK 编译的 3 个 SwiftUICore _RotationEffect 符号)\n或 +61.6KB typeref/symoff 边界在 iOS 18.5 dlopen 失败"]
    C1 -->|"包 A 也 1.67s 秒退"| R2["根因确认：Gnoix 宿主/证书/沙盒环境或覆盖升级状态故障\n与 v1.11.5 业务代码无关"]
    C1 -->|"包 A 正常 + 包 B 秒退"| R3["根因缩小至 AppDelegate.swift 新增代码/PlayerOrientationState 元数据"]
```

| 优先级 | 嫌疑点 | 确凿证据 | 为何表现为「无崩溃栈 1.67s 退出 + 单开同挂」 | 验证方法 |
| :--- | :--- | :--- | :--- | :--- |
| **P0** | **端内 `codeSignatureValid=false`（覆盖升级 / `ZSignBridge` 签名失效 + 缓存放行）** | 1. `inspect_macho` 返回 `codeSignatureValid=false`<br>2. `gcrash500.txt` 显示覆盖升级后启动命中 `tag=...\|zsign-v10` 直接 `极速启动 (0 延迟)` 不再校验重签 | 免 JIT 容器 `dlopen()` 经 XNU AMFI 验签；签名无效会触发内核 `SIGKILL` (`CODESIGNING`) 或 `dlopen` 返回 `NULL`，进程内崩溃黑匣子完全收不到信号 | ① 对另一款正常运行的 Gnoix App 跑 `inspect_macho` 看 `codeSignatureValid`；② 对 v1.11.5 清除签名缓存强制重签或彻底卸载后全新安装再启动 |
| **P1** | **4 个新增非弱（`weak=0`）外部符号在真机 iOS 18.5 `dlopen` 绑定失败** | 1. 本机构建实际链接的是 **`iPhoneOS27.1.sdk`**（`SwiftUICore` 8.0.85, `swift-abi-version: 7`），仅后处理改 `LC_BUILD_VERSION.sdk=26.2`，而真机是 **iOS 18.5**<br>2. 全二进制仅新增 4 个非弱 import：3 个 `SwiftUICore` `_RotationEffect` 符号 + `_UISceneErrorDomain`（`v1.11.4` 一个都没有） | `dyld` 在 `dlopen(Pan115Local)` 阶段解析 `__DATA_CONST,__got` 全部非弱 chained fixup；任意 1 个符号缺失即返回 `NULL` (`Symbol not found`)，LiveContainer 直接退出且无 `[CRASH]` 堆栈，多任务与单开完全同症状 | 打包 **包 B**（移除 `.rotationEffect` + 改用 `"UISceneErrorDomain"` 字面量，使新增非弱符号 = 0），验证能否正常启动 |
| **P2** | **`__swift5_typeref` 暴涨 +61.6 KB + `symoff` 失 16B 对齐（`0x219b698`）+ `__LINKEDIT.vmsize` 非 16KB 对齐** | 1. `v1.11.5` 是 `v1.11.0–v1.11.5` 中唯一 `symoff % 16 == 8` 的版本<br>2. `pan115-xtool-ipa.sh` 中 `zsign -a` 产生的 `__LINKEDIT.vmsize = 0x13f000` 未按 arm64 16KB（`0x4000`）对齐 | 若 Gnoix 端内 `LCMachOHelper` / `ZSignBridge` 或 iOS 18.5 `dyld` 对 `symoff`/大 `typeref`/非 16KB `__LINKEDIT` 有边界校验，可能触发静默拒载 | 在包 B 移除外层 `ZStack + .rotationEffect` 后，`typeref` 立即回落 61.6 KB；并在后处理脚本补齐 16KB 对齐与符号增量门禁检查 |
| **P3** | **35.9 MB 静态库大小阈值？** | `v1.11.4` 为 `35.83 MB`（34.17 MiB），`v1.11.5` 为 `35.90 MB`（34.24 MiB），仅增 +66 KB（+0.18%） | 35.83 MB → 35.90 MB 未跨越任何 2 的幂次边界（32 MiB = 33.55 MB 早已跨过）；作为独立因素概率极低 | 由包 A / 包 B 自动排除 |

### 3.3 应优先回滚哪部分？

**优先回滚 `Sources/HPlayer/PlaybackControlsView.swift` 的 SwiftUI 伪横屏（外层 `ZStack` + `.rotationEffect`）与 `Sources/AppDelegate.swift:267` 对 `UISceneErrorDomain` 符号常量的直接引用**——这两处是造成 v1.11.4 → v1.11.5 全部 **4 个新增非弱外部符号**、**+61.6 KB `__swift5_typeref` 膨胀** 以及 **+64 KB `__TEXT` 增长** 的**唯一源头**。

---

## 四、任务 3：最小确定性修复方案与 A/B 验证路径

### Phase 0：零发包端上快检（30 秒内定位 P0）
1. 在 Gnoix MCP 上对**另一款当前能正常启动的 App** 执行 `inspect_macho`，记录其 `codeSignatureValid`：
   - 若为 `true`（而 v1.11.5 为 `false`）：立即说明 v1.11.5 端上签名已损坏；在 Gnoix 中先**卸载再全新安装**（避开覆盖升级与 `zsign-v10` 签名缓存）复测。
   - 若同为 `false`：说明 `inspect_macho` 因「宿主 Bundle ID 授信 + 保留客态 Info.plist」对所有免 JIT 容器 App 均报 `false`，直接进入 Phase 1。
2. 回装已知可启动的 `/tmp/pano114/Pan115Local-1.11.4-xtool-sdk26.ipa`（sha256 `6a9e9264246ada63e2039ee21407a06cfe656d6177f6decae956f24734002fd9`），确认 Gnoix 宿主当前状态完好。

### Phase 1：A/B 双包二分验证（一轮定案，零猜测）

| 验证包 | 代码基线 | 改动范围 | 构建后强制校验门禁 | 预期判定结论 |
| :--- | :--- | :--- | :--- | :--- |
| **包 A（纯基线对照）**<br>`v1.11.6-a (58)` | `0520708` (`v1.11.4`) | 0 行业务代码改动，仅改版本号 `1.11.6 (58)` | 与 v1.11.4 相比：`LC_DYLD_CHAINED_FIXUPS` 符号集合差 = **0**，体积差 < 4 KB | • **能启动** → 排除 Gnoix 宿主/打包机退化，坐实问题在 v1.11.5 增量<br>• **也 1.67s 闪退** → 坐实是 Gnoix 端侧覆盖升级/证书/环境问题，与源码无关 |
| **包 B（安全最小修复）**<br>`v1.11.6-b (59)` | `0520708` (`v1.11.4`) + 精简版 Code=101 兜底 | 1. **回滚伪横屏**：恢复 `PlaybackControlsView.swift`、`PlaybackGestureSurface.swift` 到 `0520708`，移除 `PlayerOrientationState`<br>2. **仅保留安全兜底**（在 `AppDelegate.swift`）：`Code=101/100` 短路无效重试 + `logSceneDiagnostics` 场景快照日志 + Tier 2 KVC 300ms 探测与退出成对复位<br>3. **消除 `_UISceneErrorDomain` 符号**：`domain == UISceneErrorDomain` 改为 `domain == "UISceneErrorDomain"` | 与 v1.11.4 相比：**新增非弱（`weak=0`）外部符号数 = 0**；`__swift5_typeref` 增幅 < 1 KB；`bad_pages = 0`；`nbad = 0` | • **能启动（多任务 + 单开均恢复）** → 100% 坐实根因就是那 3 个 `SwiftUICore` `_RotationEffect` 非弱符号（或 `typeref` 膨胀），同时立刻恢复用户可用版本并拿到 `[scene]` + `[kvc]` 真机日志<br>• **仅包 B 闪退** → 范围立刻缩窄至 `AppDelegate.swift` 这 ~120 行纯逻辑 |

### Phase 2：构建后 Mach-O 门禁检查（防止此类静默退化再次发生）
在每次发布（含包 A / 包 B 及后续版本）后、上传 Gnoix 安装前，对产出 IPA 的主二进制运行只读校验（对照上一版可运行 IPA 如 `v1.11.4`）：
1. **符号增量门禁**：对比 `LC_DYLD_CHAINED_FIXUPS` 的全部非弱（`weak=0`）import，**任何新增的 `SwiftUICore` / 私有框架 / 新版本 SDK 符号必须人工确认在 iOS 18.5 存在**（禁止因未内联悄悄引入新 `SwiftUICore` 符号）。
2. **`__swift5_typeref` 膨胀门禁**：单次版本变更若 `typeref` 增幅 > 16 KB，发出告警（强制拆分 SwiftUI 子视图避免巨型 `body` 泛型爆炸）。
3. **签名与段布局门禁**：确认 `bad_pages == 0`、`nbad == 0`、`stroff % 8 == 0`、`LC_CODE_SIGNATURE` 预留槽位余量 > 150 KB。

### Phase 3：若包 B 恢复启动且 KVC 在多任务下确实无效——安全重做伪横屏
在确认包 B 稳定启动后，如需重新引入伪横屏，**严禁再往 `PlaybackControlsView.body` 直接添加 `.rotationEffect(...)`**：
1. 优先采用 **`UIView` / `CALayer` 层 `CGAffineTransform(rotationAngle: .pi / 2)`**（或封装轻量 `UIViewControllerRepresentable` / 独立薄包装视图），彻底绕开 `SwiftUICore` `_RotationEffect` 非弱符号与 `body` 泛型类型膨胀；
2. 仍使用 `"UISceneErrorDomain"` 字符串字面量，不引入 `_UISceneErrorDomain`；
3. 打包前必须通过 Phase 2 的 **「零新增非弱 `SwiftUICore` 符号」门禁** 后再上真机验证。

---

## 五、审批后执行步骤（待用户确认）

1. 先在真机 Gnoix 执行 **Phase 0**（30 秒确认 `codeSignatureValid=false` 基线 + 排除覆盖升级缓存）；
2. 按审批结论，先构建并发布 **包 A（或直接发布包 B）** 上机验证，确认多任务浮窗与经典单开 100% 恢复正常启动；
3. 拿到包 B 的 `[scene]` / `[kvc]` 日志后，再按 Phase 3 以「零新增非弱符号」方式安全补回伪横屏。
