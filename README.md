# zero-beat GUI · 零拍图形客户端

面向 **Android、Linux 与 macOS 桌面**（Windows 为 P7 候选）的 [zero-beat](https://github.com/Sheyiyuan/zero-beat) 跨平台图形客户端。

界面采用 **Flutter** 构建，复用公开 Go `session` SDK 的曲库、搜索、登录、下载、跨设备同步与播放队列决策，音频输出由 Dart 侧的 `media_kit`（libmpv）驱动。

> **发布状态**：Android **`v0.1.2` 测试补丁版**修复网易云歌单加载。安装前请先同步或备份数据，旧版用户需卸载旧 APK 后重新安装。详见 [v0.1.2 发布说明](docs/release-notes-v0.1.2.md)。
> Linux / macOS / Windows 桌面安装包暂缓发布（Linux 桌面支持本地源码构建）；TUI / core `v0.8.0` 仍未发布，主仓库 `releases/latest` 指向 TUI `v0.7.2`。

---

## 界面预览（Android 实机截图）

| 曲库主页（浅色） | 曲库主页（深色） | 正在播放 |
| :---: | :---: | :---: |
| <img src="docs/images/android-home-light.png" width="230" alt="Android 曲库主页浅色主题" /> | <img src="docs/images/android-home-dark.png" width="230" alt="Android 曲库主页深色主题" /> | <img src="docs/images/android-playing.png" width="230" alt="Android 正在播放页面" /> |
| 多音源歌单列表与底部播放栏 | 深色主题、来源图标与环形进度条 | 封面、音源标签、歌词/片段与播放控制 |

| 歌单详情 | 我的与同步 |
| :---: | :---: |
| <img src="docs/images/android-playlist.png" width="230" alt="Android 歌单详情页" /> | <img src="docs/images/android-mine.png" width="230" alt="Android 我的与同步页面" /> |
| 大歌单分页加载、多选批量操作 | 下载管理、Git 自动同步与账号状态 |

---

## 核心特性

- **多音源统一曲库**：支持 B 站、网易云音乐与本地音乐歌单，支持平台歌单导入、混合歌单与大歌单分页读取。
- **歌词与内容浏览**：实时滚动歌词、评论与相关推荐、歌手／UP 主主页、播客电台与节目播放。
- **后台播放与系统媒体控制**：Android 支持后台持续播放、系统媒体通知与锁屏控制（`audio_service`）；桌面端支持托盘／小窗与 MPRIS / Now Playing。
- **Git 跨设备同步**：与 zero-beat TUI 共用同一套同步仓库格式（新建 `meta.v=3`，兼容已有 v2 加密仓库），支持歌单、歌词偏移与单曲增益同步；登录态同步默认关闭，按设备单独启用。
- **离线下载**：Go 核心共享传输，Android 端通过原生 libav 无损封装并写入歌名／歌手／专辑元数据，无需外部 `ffmpeg` 可执行文件。

---

## 快速安装与本地开发

### 安装 Android 测试包（侧载）

当前测试版提供 `arm64-v8a` 调试签名 APK，要求 **Android 7.0（API 24）及以上**：

1. 从 Release 页面下载 `zero-beat-gui-0.1.2-android-arm64-release.apk`（推荐日常测试，体积更小更流畅；如需连接 Flutter DevTools 排障可下载 `-debug.apk`）。
2. 从 v0.1.1 升级时，先同步或备份数据，再卸载旧版。随后在手机上打开 APK 并允许「安装未知来源应用」，也可通过 USB 使用 `adb` 安装。

```bash
adb install zero-beat-gui-0.1.2-android-arm64-release.apk
```

> 调试密钥签名仅供侧载测试，覆盖安装时请保留同一签名渠道。当前验收进度与已知边界见 [完整功能验收](docs/17-full-gui-parity.md) 与 [Android 设备验收](docs/18-android-device-validation.md)。

### 本地源码构建

在集成仓库 `zero-beat/` 根目录加载局部开发工具链后即可构建：

```bash
source zero-beat-gui/tool/dev-env.sh
make check-gui      # 运行 Go 与 Dart 测试及契约检查
make gui-android    # 一次性构建 Android arm64 原生库与 release / debug 双 APK
make gui-linux      # 构建 Linux 桌面调试 bundle
```

- Android arm64 构建会校验固定 FFmpeg 源码、编译原生 `libzeroremux.so` 与 Go 核心，并验证 APK 的依赖闭包与 16KB 页对齐。
- 运行方式及隔离测试数据目录方法见 [应用说明](app/README.md) 与 [开发环境配置](docs/12-development-environment.md)。

---

## 目标平台矩阵

| 平台 | 优先级 | 当前状态 | 说明 |
| --- | --- | --- | --- |
| Android | P0 | **测试版已发布（v0.1.2）** | 触屏曲库与播放、后台播放、媒体通知/锁屏、跨设备同步 |
| Linux 桌面 | P1 | 支持本地构建，暂缓发包 | 与 TUI 共用数据、同一把实例锁、托盘/小窗继续播放、MPRIS |
| macOS | P1 | 规划与适配中，暂缓发包 | 与 TUI 共用 `~/Library/Application Support/zero-beat`、非沙盒、DMG 公证（[11-macos](docs/11-macos.md)） |
| Windows | P7 候选 | 排在 v0.1 之后 | GUI 可适配；需要 Windows 构建环境（[10-windows](docs/10-windows.md)） |
| iOS | **不做** | 不支持 | 与 macOS 无关：不做 iOS 目标、不构建 |

---

## 和 zero-beat 的关系

- **数据共享**：桌面复用 TUI 的目录解析（Linux 默认 `~/.config/zero-beat/` 且尊重 `XDG_CONFIG_HOME`；macOS 使用 `~/Library/Application Support/zero-beat`；Windows 使用 `%APPDATA%\zero-beat`）；跨设备只共享同步仓库，登录态同步默认关闭，每台设备单独启用。
- **本地布局**：本仓库作为集成仓库 `zero-beat` 的 `zero-beat-gui/` 子模块，与 `zero-beat-core`、`zero-beat-tui` 并列；历史导入来源见 [IMPORT.md](IMPORT.md)。
- **代码复用**：GUI 通过公开 `session` 门面使用核心，**不 import `internal/`**，也不 fork/复制。核心对 oto / Bubble Tea 的传递依赖已在 TUI 阶段移除。
- **同步不 fork**：git CLI / go-git 两个后端都放在 `zero-beat-core` 的 `sync` 包里，GUI 只选后端；仓库格式与合并逻辑只有一份。
- **界面独立**：TUI 面向终端继续演进；GUI 桌面鼠标优先并提供常用快捷键，Android 触控优先，两端独立设计导航与返回栈。
- **实例互斥**：桌面端 GUI 与 TUI 共用 `instance.lock`，同一数据目录只能有一个在运行；Android 无 TUI，不需要该锁。

---

## 架构一览

```text
┌────────────────── Flutter App（Linux/Android/macOS 单进程） ──────────────┐
│  UI（手机 / 桌面独立设计）        audio_service / 通知 / 锁屏 / 托盘      │
│        │                                   │                             │
│        └──────────────┬────────────────────┘                             │
│                       │ 引擎命令 / 播放状态                               │
│                 media_kit（libmpv）                                       │
│                       │                                                   │
│   Go 核心（Linux/Android: libzero.so；macOS: libzero.dylib；Windows: exe）│
│   session（session/DTO/Engine）· store · app · player · sync · instance  │
└───────────────────────────────┬──────────────────────────────────────────┘
                                │ NDJSON / JSON-RPC（桌面回环／Android 私有 socket，随机 token）
                                │
             UI 与 Go 核心同进程（Windows 为子进程），RPC 只是语言边界
```

桌面端另有：

```text
TUI（zero） ── 同一把 instance.lock ── GUI（Flutter）
```

> Windows 用 `zero-core.exe` sidecar，避免 MinGW 编 Go DLL；Linux/Android 用 `libzero.so`，macOS 用 `libzero.dylib`。RPC 协议四端一致。

### 关键架构决策

| 决策 | 内容 | 记录 |
| --- | --- | --- |
| 技术栈 | Flutter UI + Go 核心（Linux/Android/macOS c-shared，Windows sidecar）+ 本机 NDJSON RPC | [ADR-0002](docs/decisions/0002-stack.md) |
| 模块边界 | zero-beat 新增公开 `session` / `sync`；GUI 不 import `internal/` | [ADR-0006](docs/decisions/0006-module-boundary.md) |
| 播放 | Go `player.Controller` 保留队列/模式/重试；Dart 用 media_kit 做音频引擎，loudnorm 保留 | [ADR-0003](docs/decisions/0003-playback.md) |
| Android 下载 | Go 共享传输；原生 libav 无损封装并写入歌名／歌手／专辑，不执行外部 ffmpeg | [ADR-0009](docs/decisions/0009-android-download.md) |
| 进程与生命周期 | Linux/Android/macOS 单进程；Windows 为 `zero-core.exe` sidecar；关窗退到小窗/托盘/Dock 继续播放 | [ADR-0004](docs/decisions/0004-single-instance.md) |
| 数据与同步 | SQLite 本机；共用 core 同步格式与默认关闭的登录态同步；每轮开始前选择 git CLI / go-git，业务失败不中途切换 | [ADR-0005](docs/decisions/0005-sync.md) |
| macOS | 非沙盒以共享 TUI 数据；Developer ID + 公证；不走 Mac App Store | [ADR-0008](docs/decisions/0008-macos.md) |
| 平台范围 | Android + Linux + macOS；Windows 为 P7 候选；iOS 不做 | [ADR-0001](docs/decisions/0001-targets.md) |

### 复用边界

| 通过 `session` 复用（Go） | 重写（Flutter/Dart） | 平台迁移 |
| --- | --- | --- |
| `store`（SQLite、迁移、队列持久化） | 全部 UI 与导航 | 数据目录（Android 沙盒 / macOS `~/Library/Application Support` / Windows `%APPDATA%`） |
| `app`（搜索、解析、歌词、歌单、登录、下载） | 播放引擎（media_kit） | `sync`：git CLI / go-git 双后端 |
| `source` / `source/bilibili` / `netease` | Android 通知/锁屏（audio_service） | 下载完成处理器：桌面 ffmpeg / Android libav |
| `player.Controller`（队列、模式、预取、重试） | 桌面托盘、小窗、窗口管理 | 本地文件夹歌单（Android SAF） |
| `sync` / `library` / `lyrics` | 设置、主题、GUI 常用快捷键、登录二维码与本机网页登录 | MPRIS（Linux）/ SMTC（Windows）/ Now Playing（macOS） |
| `sysmedia`（Linux MPRIS）、`instance`（flock / LockFileEx） | macOS 非沙盒 entitlement 与公证 | macOS 关闭沙盒 |

---

## 文档索引

| 文档 | 内容 |
| --- | --- |
| [v0.1.2 发布说明](docs/release-notes-v0.1.2.md) | 修复网易云歌单加载，包含新签名安装说明 |
| [v0.1.1 发布说明](docs/release-notes-v0.1.1.md) | Android arm64 测试补丁版的修复内容、安装范围与对应源码 |
| [v0.1.0 发布说明](docs/release-notes-v0.1.0.md) | Android arm64 首个测试包的安装范围、未包含内容和对应源码 |
| [00-overview](docs/00-overview.md) | 目标、非目标、术语、兼容承诺、设计原则 |
| [01-architecture](docs/01-architecture.md) | 进程模型、层次、启动序列、播放数据流、失败处理 |
| [02-rpc](docs/02-rpc.md) | 传输、信封、方法/事件清单、DTO 规则、安全 |
| [03-playback](docs/03-playback.md) | 播放分工、loudnorm、片段、Android/macOS/Windows 系统组件 |
| [04-sync-and-data](docs/04-sync-and-data.md) | sync v2 字节契约、三方合并/提交历史、SQLite、Android 下载与存储 |
| [05-lock-and-lifecycle](docs/05-lock-and-lifecycle.md) | flock、关窗/小窗/托盘、二次启动、退出与崩溃 |
| [06-build-release](docs/06-build-release.md) | 工具链、构建、签名、CI、AGPL |
| [07-roadmap](docs/07-roadmap.md) | 阶段拆分、验收标准、估算 |
| [08-risks](docs/08-risks.md) | 风险清单与缓解、go/no-go 检查点 |
| [09-evaluation](docs/09-evaluation.md) | Wails / Flutter / 纯 Dart 的对比与结论 |
| [10-windows](docs/10-windows.md) | Windows P7：构建、SMTC、托盘/小窗、安装、CI |
| [11-macos](docs/11-macos.md) | macOS P1：非沙盒、audio_service、公证、DMG、CI |
| [12-development-environment](docs/12-development-environment.md) | 本机 Flutter、Android SDK、JDK 配置与实测结果 |
| [13-product-and-interaction](docs/13-product-and-interaction.md) | 桌面／移动端两套交互、页面、状态与常用快捷键 |
| [14-implementation-plan](docs/14-implementation-plan.md) | D0–D5 实施清单、依赖关系与联合发布门槛 |
| [17-full-gui-parity](docs/17-full-gui-parity.md) | 本轮功能矩阵、自动检查和设备验收状态 |
| [18-android-device-validation](docs/18-android-device-validation.md) | Android 16 扫描／出声／歌词验收、后台连接与 SAF 修复、设备待验证项目 |
| [15-design-preview](docs/15-design-preview.md) | 十三张 SVG 画板、四套配色与预览入口 |
| [设计预览](design/index.html) / [设计规范](design/README.md) | 离线切换桌面与移动端画板、共享视觉 token |
| [Dart 数据契约](packages/zero_beat_core/README.md) | 扩展 DTO、生成与校验、与当前 core 的对应边界 |
| [应用说明](app/README.md) | 本地运行、调试命令与隔离测试数据目录 |
| [decisions/](docs/decisions/) | ADR-0001 ~ ADR-0009 |
| [迁移指南](../docs/monorepo-and-sync.md) | 模块布局、版本标签、双 Git 后端 |
| [TUI 架构](../ARCHITECTURE.md) | 现有 TUI 的分层与模块清单 |
| [IMPORT.md](IMPORT.md) | 从原 GUI 仓库导入的来源记录 |

---

## 许可与声明

与 zero-beat 一致，本项目采用 [AGPL-3.0](LICENSE) 开源许可。Go 核心以 c-shared（Linux/Android/macOS）或 sidecar（Windows）形式随 App 分发，整个应用按 AGPL 发布；不分发闭源构建。

本项目仅供学习、研究与技术交流，不用于商业用途。B 站与网易云音乐的音频、封面、商标等内容版权归对应平台及权利人所有。
