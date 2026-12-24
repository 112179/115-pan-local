# 115 云下载 · Local（免服务器版）

在 iPhone 上扫码登录 115，**直连 115 服务器**浏览网盘、解析直链并播放，不需要任何后端服务器。

> 最新版本：**v1.8.3** —— [下载 Release](https://github.com/112179/115-pan-local/releases/latest)

## 功能

- **扫码登录**：App 内调用 `qrcodeapi.115.com`，Cookie 存 Keychain
- **云盘浏览**：目录分页、搜索、筛选、文件管理（重命名 / 移动 / 删除 / 新建文件夹）；最近目录短期缓存，名称 / 大小排序（仅已加载项目）
- **直链播放**：App 内完成 AES-128-CBC + RSA + LZ4 解析，不经过第三方
- **播放器（v1.6 起换用 AetherEngine）**
  - FFmpeg 解封装 + VideoToolbox 硬解 + AVPlayer 出画，Apple 不支持的编码走 dav1d / libavcodec
  - HDR10 / HDR10+ / HLG / 杜比视界走原生通路
  - SRT / ASS / PGS 字幕自绘（描边、颜色、ASS 定位）
  - 手势：单击显隐、双击快进/快退、横向拖动进度、长按倍速；纵向左侧调亮度、右侧调音量
  - 播放历史 / 继续观看、上一集 / 下一集、可选自动连播、睡眠定时
  - 进度条带缓冲区间、拖动跟手不回弹、实时网速、分段加载动画
  - 音轨 / 字幕切换、倍速（0.5×–2×）、断点续播、横竖屏
  - 起播优化：探测预算限制为 8 MB / 5 秒、快速起播、首段切片默认 2 秒、启动时预热引擎（v1.8.1）
- **调试**：设置 → 调试 → 「MCP 调试服务」开关（默认关闭）。开启后仅在本机 `127.0.0.1:18315/mcp` 提供 MCP（Streamable HTTP）服务，供 Minis 直接读取诊断并执行有限调试操作（v1.8.2）
- **云下载任务**：列表 / 暂停 / 继续 / 重下 / 删除 / 新建 magnet；选择保存位置时可**新建文件夹**，并会**记住上次选择的保存目录**（v1.7.3）；常用保存目录可**收藏**（v1.7.5），收藏的文件夹可**点进去**选它或它的子文件夹（v1.7.6）；提交前查重、显示提交进度与部分失败结果；任务分页刷新更稳，支持筛选和最多 20 条批量操作（v1.8.0）；任务行显示「添加于 / 完成于」时间（v1.8.1–v1.8.2）；新建云下载页右上角可一键粘贴剪贴板（空则填入、非空换行追加）；收藏的文件夹点开直接进入其目录并可切回根目录（v1.8.3）

## 系统要求

- iOS 18.0+（AetherEngine 的硬性要求）

## 安装

Release 里是**未签名 IPA**，需要自行签名：

- Windows：Sideloadly + 免费 Apple ID（7 天有效）
- 或者 AltStore / SideStore / 自签工具

```bash
shasum -a 256 Pan115Local-1.8.3-unsigned.ipa
```

## 构建

工程用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 描述，CI 在 GitHub Actions 上跑：

```bash
xcodegen generate
xcodebuild -project Pan115Local.xcodeproj -scheme Pan115Local \
  -sdk iphoneos -configuration Release CODE_SIGNING_ALLOWED=NO build
```

- Runner：`macos-26-intel` + Xcode 26.3（`ci/patch_aether.py` 绕过 Xcode 26 的类型检查超时）
- 依赖：`AetherEngine 7.68+`、`BigInt`（SPM）
- 产物：未签名 IPA（约 12 MB）

### 用 xtool 交叉编译（Linux，无需 Xcode）

仓库自带 `Package.swift` / `xtool.yml` / `Support/Info-xtool.plist`，可直接用 [xtool](https://github.com/xtool-org/xtool)（1.24+）在 Linux 上编译出同样的未签名 IPA：

```bash
xtool dev build -c release --ipa
# 产物：xtool/Pan115Local.ipa
```

增量编译只需十几秒；`Package.resolved` 已锁定依赖版本。

## 与 `115-pan-ios` 的关系

| | 115-pan-ios | 本仓库（Local） |
|---|---|---|
| 架构 | 薄客户端 + 自建 FastAPI | 纯客户端 |
| 登录 | 服务端持有 Cookie（也支持 App 内扫码） | App 内扫码，Cookie 存 Keychain |
| 直链 | 服务端 `p115client` 解析 | App 内直接解析 |
| 依赖 | 需要一台服务器 | 无 |

## 技术要点

见 [docs/115-protocol.md](docs/115-protocol.md)：115 的直链接口使用**固定密钥 AES-128-CBC + LZ4**，不需要 ECC/RSA，Swift 用 CommonCrypto 即可实现；扫码登录走公开的 `qrcodeapi`。

## 免责声明

个人自用工具。接口来自 115 网页/客户端协议，可能随官方更新失效；请仅用于访问自己的账号与文件，不要用于分发或商业用途。
