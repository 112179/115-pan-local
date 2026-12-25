# 115 云下载 · Local（免服务器版）

在 iPhone 上扫码登录 115，**直连 115 服务器**浏览网盘、解析直链并播放，不需要任何后端服务器。

> 最新版本：**v1.10.0** —— [下载 Release](https://github.com/112179/115-pan-local/releases/latest)

## 功能

- **扫码登录**：App 内调用 `qrcodeapi.115.com`，Cookie 存 Keychain；扫码页可切换登录类型（iPhone 原生 / iPad / 安卓 / 支付宝小程序 / 微信小程序），切换后自动刷新二维码（v1.8.9）
- **登录信息复制 / 导入（v1.9.5）**：设置 → 账号（或扫码页）可通过剪贴板把 115 登录 Cookie 导出给其他 App 或从其他 App 导入，两个 App 共用同一个 115 登录会话
- **油猴（用户）脚本（v1.10.0）**：网页首页和地址栏菜单新增「油猴脚本」管理器，支持开关/删除/从剪贴板或网址安装；支持 `@match` / `@include` / `@exclude` 匹配和基础 GM API；内置已适配 98堂镜像域名的「98堂-SHub增强面板」脚本
- **内置网页浏览（v1.9.4）**：底部栏最右侧「网页」标签内置 WKWebView 浏览器；首页是搜索栏 + 收藏网址网格（自动识别网站名称与 favicon 图标，可添加/编辑/删除）；网页内自动识别 115 分享 / 磁力 / ed2k 链接并一键加入云下载；支持自动+手动选点去广告、固定网页缩放、独立首页按钮；顶部地址栏 3.5 秒自动隐藏，再次点击底部「网页」图标唤醒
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
- **调试 / 日志查询（v1.8.5）**：设置 → 调试 → 「日志查询」，查看本次运行期间记录的诊断日志与 API 请求（只含脱敏元数据，不含 Cookie、请求体或完整直链），支持关键词筛选、复制和分享；重启 App 后清空。原 MCP 调试服务已移除
- **快捷指令 / URL Scheme（v1.9.1）**：`pan115local://add?url=<链接>`（或 `urls=` / `text=`，多个用换行）可直接打开「新建云下载」并预填链接。**Gnoix 容器内**需再包一层 `gnoix://open-url?url=<URL 编码后的 pan115local 链接>`，由 Gnoix 路由给容器 App
- **云下载任务**：列表 / 暂停 / 继续 / 重下 / 删除 / 新建 magnet；选择保存位置时可**新建文件夹**，并会**记住上次选择的保存目录**（v1.7.3）；常用保存目录可**收藏**（v1.7.5），收藏的文件夹可**点进去**选它或它的子文件夹（v1.7.6）；提交前查重、显示提交进度与部分失败结果；任务分页刷新更稳，支持筛选和最多 20 条批量操作（v1.8.0）；任务行显示「添加于 / 完成于」时间（v1.8.1–v1.8.2）；新建云下载页右上角可一键粘贴剪贴板（空则填入、非空换行追加）；收藏的文件夹点开直接进入其目录并可切回根目录（v1.8.3）；新建页显示剩余云下载次数，保存位置/收藏置顶、下载链接输入框置底（v1.8.4）；修复剩余次数字段解析并新增日志查询（v1.8.5）；针对 Gnoix/LiveContainer 容器优化轮询、预热与日志开销（v1.8.6–v1.8.7）；扫码页可切换登录类型（v1.8.9）；播放列表支持顺序/列表循环/单集循环/随机播放、跳过片头片尾、字幕字号持久化；网盘支持多选批量复制/移动/删除与收藏（v1.9.0）

## 系统要求

- iOS 18.0+（AetherEngine 的硬性要求）

## 安装

Release 里是**未签名 IPA**，需要自行签名：

- Windows：Sideloadly + 免费 Apple ID（7 天有效）
- 或者 AltStore / SideStore / 自签工具

```bash
shasum -a 256 Pan115Local-1.10.0-unsigned.ipa
```

## 构建

发布包使用 [xtool](https://github.com/xtool-org/xtool) 在 Linux 上交叉编译（VPS 环境为 xtool 1.24.0 + iPhoneOS 26.2 SDK）。仓库自带 `Package.swift` / `xtool.yml` / `Support/Info-xtool.plist`：

```bash
xtool dev build -c release --ipa
# 产物：xtool/Pan115Local.ipa
```

发布前会对 IPA 做后处理：剥离调试符号、对齐字符串表、修正 `LC_BUILD_VERSION.sdk` 为 26.2、补齐 `Assets.car` 与 `CFBundleIcons` 图标资源；然后推送 tag `vX.Y.Z`，由 `publish-xtool-release.yml` 仅做校验并上传到 GitHub Release（不在 GitHub Actions 里构建）。Xcode 构建工作流只保留手动触发作为备用入口（`macos-26-intel` + Xcode 26.3 + `ci/patch_aether.py`）。

- 依赖：`AetherEngine 7.68+`、`BigInt`（SPM）
- 产物：未签名 IPA（约 11 MB）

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
