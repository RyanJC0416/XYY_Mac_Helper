# XYY_Mac_Helper

macOS（Apple Silicon / Metal）上的《逍遥游》Unity 全流程原生工作台：集成了 **Metal / 跨平台 6 模块工程适配**、**卡死监控 Watchdog**、**灵枢原生导表与 BinTools 监听**、**原生提交工具**、**TAPD 看板与置顶浮窗**、**原生 QA 御令台（QAGM）**、**原生 PSP 服务器版本工具**与**打包版客户端（QAGM 分发 + CrossOver 跑测）**。

**当前版本**: v2.17.3 · 同事上手看 [ONBOARDING.md](ONBOARDING.md) · [Releases](https://github.com/RyanJC0416/XYY_Mac_Helper/releases) · 详细变更见 [CHANGELOG.md](CHANGELOG.md)

---

## 工作台功能一览（统一 Apple macOS HIG 导航）

采用单一两栏 `NavigationSplitView` 工作台（支持 `⌘1`–`⌘8` 与 `⌘,` 快捷键切换、全应用统一 macOS HIG 悬浮反馈）及独立置顶 **TAPD 浮窗 / QA 御令台 / PSP 服务器版本** 窗口：

### 1. 总览与守护（`⌘1`）

- **卡死监控（Watchdog v5）**：监控 Unity 主线程心跳（默认 12s / 编译期 45s / 防误杀采样与 90s 硬上限），超时自动抓取堆栈与 `Editor.log` 快照并安全终止 Editor，避免整机被 Metal GPU 拖死。
- **进程管理**：实时监控 Editor / Hub / 导入 Worker 进程，支持带异步诊断快照的安全结束。
- **协同服务中枢**：一键启停 `BinTools 自动服务`，直达 **导表 / 提交 / TAPD / QA 御令台 / PSP 版本 / Mac 适配**。

### 2. 导表工具（`⌘2`）

- **纯标准库零公式导表引擎（`Resources/exporter/xyy_exporter.py`）**：直接读取 `original_excel/` 大表并导出零公式小表（自动全工作簿重算 `sharedStrings`、`@`/`t="str"` 兼容与 `.bytes` 生成），同时将大/小表自动 `p4 edit` / `p4 add` 进目标 CL（绝不将 `data.bytes` 混入 CL）。
- **BinTools 常驻监听**：监视 `excel` / `rule` / `BinToolsConfig`，改动 1 秒后自动增量生成 `data.bytes`；若工作区尚无 macOS 原生 `BinCmd`，支持自动调用本机 `dotnet build`（`osx-arm64`）构建。
- **CLI 与 MCP 接入**：配套 `~/.local/bin/xyy-export` CLI 与 `mcp_server.py`（供 Antigravity / AI Agent 调取导表与 CL 校验）。

### 3. 提交工具（`⌘3`）

- **原生 Perforce 工作台（`Resources/submit/xyy_submit.py`）**：运行时自动从当前 Perforce 工作区动态加载环境预设与 CheckServer 规则，不硬编码任何密钥或环境地址。
- **完整提交链路**：Pending CL 管理、CheckServer 预检规则匹配与 Jenkins 控制台日志追踪、一致性守卫与 Shelve 备份（`SubmitConsistencySnapshot`）、**对比入库（Reconcile）**（POSIX 路径与 `.bytes` 防误选过滤）。
- **无超时流式同步与冲突二次处理**：按预设分路径无超时拉新；遇到本地修改/已检出冲突文件时列出结构化清单供二次勾选，支持**直接覆盖（不备份）** / **备份并覆盖**（精准单文件 `p4 sync -f`，自动保护已检出文件）或**保留修改并移入 CL**。
- **关联 TAPD**：CL 描述编辑器内置 **`关联 TAPD`** 弹出选择器，选中单子后直接替换当前 CL 描述，避免重复追加拼接。

### 4. TAPD 看板与置顶浮窗（`⌘4`）

- **OAuth 2.0 PKCE + TAPD MCP 客户端（`Sources/TapdClient.swift`）**：浏览器一键授权登录（`127.0.0.1` 回环回调，自动刷新 Token），同步本人负责的 Story / Task / Bug，支持逾期/今日/本周紧迫度分层展示。
- **高频提效**：一键 **开始 / 完成** 改状态、**一键复制 P4 关联文本**、标题直跳网页详情；支持工作台双列自适应看板与独立可调透明度的置顶 **「TAPD 浮窗」**。

### 5. QA 御令台（`⌘5`）

- **原生 Unity 桥接客户端（`Sources/QagmClient.swift` / `QagmView.swift` / `QagmInspectorsView.swift`）**：无代理直连本地 `Summer.QAGM`（自动扫描 `bridge.json` 与 `127.0.0.1:8790–8799`），并动态从本地工作区识别共享服务（ShareServer），支持独立置顶窗。
- **7 大调试模块**：**GM 指令**（单条/批量/混排/预设导入）、**战斗调试**（9 项开关倍率与 `/battle/state` 诊断）、**NPC 调试**（属性分页编辑、GOAP 行为、BUFF/Intent/派发）、**任务调试**（600ms 实时轮询、真实完成、跳过过场）、**传送与位置**、**物件与监控**（800ms 实体监控与 Verb 日志）以及**账号与环境**（服务器时间与 Wwise 静音）。

### 6. PSP 服务器版本（`⌘6`）

- **零依赖原生 SSH/资源同步引擎（`Resources/psp/xyy_psp.py` / `Sources/PspClient.swift` / `PspView.swift`）**：不再依赖 CrossOver/Wine，基于 macOS 原生 OpenSSH `ControlMaster` 复用连接与 `SSH_ASKPASS` 安全鉴权，运行时动态读取工作区 `Server.xml` / `Command.xml` / `ButtonCfg.xml` / `ResPathCfg.xml` / `OtherCfg.xml` / `version.cnf`。
- **4 大工作分区与独立置顶窗**：可搜索服务器选择器、15 秒自动心跳续锁（`{p4user}_{hostname}@{ip}` 对齐原版格式，顶栏直显占用者与断开自动释放）；**服务与资源**（启停/暴力启停、纯 Python 原生地形 `split → combine` 合并、结构校验、MD5/XML 去噪增量 `tar.gz` 上传与配表热更/重启、动态 `ButtonCfg.xml` 快捷按钮）；**版本更新**（Trunk/Branch/Res 分类、不删档/删档/自动上传/热更新）；**角色与时间**（存档拷贝粘贴、改服时间、日志压缩、清库）与**终端命令**（带二次确认与本地审计日志）。

### 7. 打包版客户端（`⌘7`）

- **原生 QAGM HTTP 分发客户端（`Resources/launcher/xyy_launcher.py` / `Sources/LauncherClient.swift` / `LauncherView.swift`）**：运行时动态读取工作区 `client/dev/tools/qagm/Build/launcher.conf`（零硬编码地址或凭据），完整对接 QAGM 分发服务（`branches.json` / `latest.json` / `versions.json` / `manifest.tsv` / `diff-r*.tsv`），无需 `svn`，且无 `.svn` 双倍空间占用。
- **智能合并 Range 流式直写**：按 256 KB 间隙自动合并同一 `.pack` 内有效文件区间，6 路 `HTTP/1.1 Keep-Alive` 并发直写落盘并逐文件 SHA-256 原子校验，自动跳过历史包碎片死字节（20 GB 级客户端无需囤积临时包，中断后自动校验复用续传）；支持 SHA-256 校验 + HTTP Range 单文件精确修复、「清空释放空间」以及 **「拉取新版本后自动清理其他旧分支/旧包」开关（默认开启，仅保留当前一份，避免多份 20 GB 堆积）**（默认存放在本机非 iCloud 路径 `~/Games/XYY_Client_Builds`）。
- **双引擎跑测（CrossOver 推荐 + 免费开源 Wine & Apple D3DMetal 备选）**：
  - 支持在界面切换 **CrossOver** / **Wine + D3DMetal** 引擎并分别自定义 `.app` 或可执行文件路径；
  - CrossOver 模式自动初始化独立 `win11_64` 容器 `XYY_Client`；未安装 CrossOver 时提供一键切换免费开源 `Wine + Apple D3DMetal (GPTK)` 备选入口与 **Agent 一键安装提示词弹窗**（支持一键复制给本机 AI Agent 自动安装与复检），自动管理独立 Wine Prefix 并探测 `D3DMetal.framework`；
  - 双引擎均默认锁定 `D3DMetal` + `MetalFX` + `MSync` + `Rosetta AVX2` + `RetinaMode=N` 与标准 16:9 适配（带屏幕可用区等比防压扁保护、1.5 秒启动闪退回显、容器内 `Player.log` 直查与强杀）。

### 8. Mac 适配（`⌘8`）

按 **6 大模块**分组托管工程跨平台兼容，主操作按钮置顶，支持关键词搜索、待处理筛选与模块智能折叠（有差异/未进 CL/冲突自动展开，全部就绪自动收起）；所有文件只 `checkout` 进指定 CL，**绝不执行 `p4 submit`**：

| 模块 | 内容与作用 |
|---|---|
| **Metal 运行时脚本** | 5 个 C# 脚本（`MacGPUSafeGuard.cs`、`MacGPUConfig.cs`、`MacMetalBufferGuard.cs`、`MacQualityProfile.cs`、`MacVgGpuVpFixFeature.cs`）：StructuredBuffer 兜底、VG 投影修复、画质档位封顶与帧率/VSync 控制 |
| **体积云 Metal 着色器** | 7 个 `.hlsl` / `.compute`（9 处规则）：WorldVDB/DensityPreMask 越界保护、ObjectVDB 无锁写入、光线步进循环守卫与重投影 NaN 清洗 |
| **BinTools 导表工具** | 5 个文件（7 处规则）：`osx-arm64` 原生编译、屏蔽 `.bat`、Watch 模式全量复检防幽灵报错 |
| **编辑器与 P4 工具链** | 4 个文件（9 处规则）：`CmdUtils` / `PerforceUtils` macOS 适配、`data_union` 与 Cutscene 视频跨平台兼容 |
| **Wwise 音频系统** | 3 个文件（4 处规则）：Mac SoundBank 路径回退至 `Windows` 资源目录与平台分支兼容 |
| **Unity MCP 集成** | 1 个文件（5 处规则，`McpServerLifecycle.cs`）：macOS 默认走 DLL、自动定位 `dotnet` 并注入 `DOTNET_ROLL_FORWARD=Major`（Antigravity 部署已由上游原生支持） |

### 9. 设置与自动更新（`⌘,`）

- Unity 工程与 Editor 路径配置、Perforce 连接与注入 CL 选择、监控快照与 Unity 临时文件一键清理、GitHub Releases 一键应用内自动更新（App 须放在 `/Applications/`）。

---

## 快速开始

### 方式一：下载安装包（推荐）

从 [Releases](https://github.com/RyanJC0416/XYY_Mac_Helper/releases/latest) 下载 `XYY_Mac_Helper.app.zip`，解压后将 `XYY_Mac_Helper.app` **拖入 `/Applications/`**（不在此目录会触发 macOS App Translocation，导致无法应用内自动更新）。首次打开如遇提示，可右键 → 打开；若访问局域网服务（ShareServer / PSP 私服 / QAGM 分发服务）提示离线或拦截，请在「系统设置 → 隐私与安全性 → 本地网络」开启 `XYY_Mac_Helper`。

### 方式二：从源码编译

```bash
git clone https://github.com/RyanJC0416/XYY_Mac_Helper.git
cd XYY_Mac_Helper
bash build.sh
cp -R XYY_Mac_Helper.app /Applications/
```

---

## 目录与内置资源

用户运行时配置、缓存与备份全部保存在工作区外，绝不污染 Perforce：

```
~/Library/Application Support/XYY_Mac_Helper/
├── tapd/                    # TAPD OAuth Token (0600) 与缓存
├── qagm/                    # QAGM 本地预设、传送书签与会话日志
├── psp/                     # PSP 上次选服状态与写操作审计日志
├── launcher/                # 打包版客户端状态与 CrossOver 启动日志
├── submit_backups/          # 回退/一致性守卫/Force Get 自动备份
├── snapshots/               # 卡死监控与手动 kill 诊断快照
├── watchdog/watchdog.log    # Watchdog 日志
└── updates/                 # 自动更新下载与安装缓存
```

App 包内置资源：

```
XYY_Mac_Helper.app/Contents/Resources/
├── templates/               # Metal 运行时适配脚本真源
├── patches/                 # 5 组工程局部补丁定义 (.json)
├── exporter/                # 原生导表核心与 MCP 服务
├── submit/                  # 原生提交核心引擎
├── psp/                     # 原生 PSP SSH/资源同步引擎
├── launcher/                # 原生打包版 QAGM HTTP 分发与 CrossOver 引擎
└── watchdog.sh.tmpl         # 卡死监控脚本模板
```

---

## 命令行脚本（可选）

仓库根目录另提供独立命令行工具，详见 [USAGE.md](USAGE.md)：

```bash
bash kill-unity.sh              # 结束 Unity Editor + 异步保存诊断快照
bash kill-unity.sh --all        # 同时结束 Unity Hub
bash kill-unity.sh --no-snapshot
```

---

## 版本历史（摘要）

| 版本 | 要点 |
|---|---|
| **v2.17.3** | 打包版客户端新增 **「拉取新版本后自动清理其他旧分支/旧包」开关**（默认开启，拉取成功后自动回收同目录下其余 `Game_*` 旧包并回报释放空间，防止 20 GB 多版本堆积） |
| **v2.17.2** | 同步上游 Unity MCP 迭代（`CL #243650` 已官方合入 Antigravity 部署并拆分 `McpServerLifecycle.cs`）：精简 `unity_mcp_macos.json` 为仅补丁 `McpServerLifecycle.cs` 1 个文件 / 5 条纯 macOS 规则，彻底避免与上游 UI 文件冲突 |
| **v2.17.1** | 打包版客户端新增 **免费开源 Wine + Apple D3DMetal (GPTK)** 备选运行引擎、支持 **CrossOver / Wine 自定义路径选择**，并在未安装 CrossOver 或缺失 Wine/D3DMetal 时内置 **Agent 一键安装提示词弹窗**（可一键复制给本机 Agent 自动部署并复检） |
| **v2.17.0** | 新增原生 **打包版客户端（`⌘7`）**：对接 QAGM HTTP 分发协议（6 路 Keep-Alive 合并 Range 直写，跳过历史包碎片冗余，支持差分更新、校验 Range 修复与清空释放空间）+ CrossOver Apple Silicon 高性能一键拉起（D3DMetal + MetalFX + MSync + AVX2）+ 修复侧栏切换按钮双框样式 |
| **v2.16.1** | **PSP 锁服完整修复**（对齐 `{p4user}_{hostname}@{ip}`、15 秒静默心跳续锁、断开自动释放与占用者直显）+ **修复打包签名静默失败**（`/tmp` 清理扩展属性后正式签名绑定 `Info.plist` 与 `BundleIdentifier`，解决 macOS Sequoia 本地网络权限无法生效问题） |
| **v2.16.0** | 原生 **PSP 服务器版本工具**（OpenSSH 复用锁服、MD5 增量上传、原生地形合并、版本更新与角色存档）+ 提交工具冲突二次勾选 Force Get（支持不备份直覆）+ 全应用 Apple macOS HIG 悬浮反馈体系 + 关联 TAPD 改为直接替换描述 |
| **v2.15.0** | 原生 **QA 御令台（QAGM）** 7 大调试模块与独立置顶窗；补齐 `NSLocalNetworkUsageDescription` 本地网络权限声明 |
| **v2.14.1** | 「Mac 适配」重构为 6 模块分组可搜索面板；公开仓库脱敏（移除所有硬编码路径/密钥/内网地址） |
| **v2.14.0** | Apple macOS HIG 单窗 `NavigationSplitView` 工作台与统一设计组件库 |
| **v2.13.0** | 原生 TAPD 看板（OAuth 2.0 PKCE + MCP）、置顶透明浮窗与提交工具「关联 TAPD」联动 |
| **v2.12.0** | 灵枢 · 原生提交工具（CheckServer 预检、一致性守卫、Shelve、Reconcile、Sync） |
| **v2.10.0–v2.11.7** | 灵枢 · 原生导表工具（零公式小表 + `BinCmd` 常驻增量监听 + `xyy-export` MCP + 全量复检修复） |
| **v2.9.4–v2.9.6** | Unity MCP macOS 原生启动与 Antigravity 部署；消灭主窗口空转与高频子进程，常驻 CPU 降至 `<1%` |
| **v2.9.1–v2.9.3** | 体积云 Metal 闪烁/死循环修复、Wwise 音频加载修复与 Watchdog v5 防误杀 |

完整历史与排障文档：
- [CHANGELOG.md](CHANGELOG.md) — 完整变更记录
- [ONBOARDING.md](ONBOARDING.md) — 同事 5 分钟上手指南
- [USAGE.md](USAGE.md) — `kill-unity.sh` 说明
- [UPDATE_TROUBLESHOOTING.md](UPDATE_TROUBLESHOOTING.md) — 应用内更新排障

---

**运行环境**: macOS 15+ · Apple Silicon · Unity 2022.3+  
**仓库地址**: [RyanJC0416/XYY_Mac_Helper](https://github.com/RyanJC0416/XYY_Mac_Helper)
