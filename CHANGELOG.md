# XYY_Mac_Helper Changelog

## v2.17.3 - 2026-12-07 - 打包版拉取后自动清理其他旧版本开关

- **打包版客户端自动释放旧版本空间（`Resources/launcher/xyy_launcher.py` / `Sources/LauncherClient.swift` / `Sources/Views/LauncherView.swift`）**：
  - 在 `⌘7`「版本列表」卡片底栏新增 **「拉取新版本后自动清理其他旧分支/旧包」** 勾选开关（默认开启，可按需关闭，偏好持久化）。
  - 每次拉取/切换分支成功后，自动扫描存放根目录并删除其余直属 `Game_*` 旧分支包体目录（严格限定目录名与层级且跳过符号链接，不误删个人目录），并在日志中输出释放空间统计。

## v2.17.2 - 2026-12-07 - 同步上游 Unity MCP 迭代与精简 macOS 补丁

- **同步 `unity_mcp_macos.json` 适配上游重构（`Resources/patches/unity_mcp_macos.json` / `Sources/FilePatcher.swift`）**：
  - 上游已正式合入 Antigravity 部署与 UI 支持，并将 MCP 服务启停及 `.NET` 校验逻辑拆分至 `UserPackages/com.tz.unity-mcp/Editor/Core/McpServerLifecycle.cs`。
  - 移除已不再需要的 `McpCodeBuddyDeployment.cs` 与 `McpIntegrationWindow.cs` 补丁，精简为仅针对 `McpServerLifecycle.cs` 的 5 条纯 macOS 规则（非 Windows 强制 DLL 模式、`ResolveDotnetExecutable()` 自动定位 `dotnet`、注入 `DOTNET_ROLL_FORWARD=Major`、放宽支持 `.NET 8+`），彻底消除与上游 MCP 界面迭代的冲突。

## v2.17.1 - 2026-12-07 - 打包版双引擎支持（免费开源 Wine + Apple D3DMetal 备选与自定义路径）

- **免费开源 Wine + Apple D3DMetal (GPTK) 备选引擎（`Resources/launcher/xyy_launcher.py` / `Sources/LauncherClient.swift` / `Sources/Views/LauncherView.swift`）**：
  - 「运行引擎与配置」新增 **`CrossOver` | `Wine + D3DMetal`** 双引擎切换，并支持手动选择或输入自定义 **CrossOver 路径** 与 **Wine 路径**（留空自动探测 `/Applications/Wine Crossover.app`、`/Applications/Wine Stable.app`、Homebrew `wine64`/`wine`）。
  - 自动探测 Wine 内置或 `~/Library/Application Support/XYY_Mac_Helper/launcher/gptk/lib` 下的 `D3DMetal.framework`，首次启动自动初始化独立 64 位 Wine Prefix（`~/Library/Application Support/XYY_Mac_Helper/launcher/prefixes/XYY_Client`），注入 `WINEMSYNC=1`、`D3DM_ENABLE_METALFX=1`、`ROSETTA_ADVERTISE_AVX=1`、`RetinaMode=N` 与 `DYLD_FALLBACK_LIBRARY_PATH` / `WINEDLLPATH`，并支持查容器内 `Player.log`。
  - 未安装 CrossOver 或 Wine/D3DMetal 缺失时，顶部提示条与右侧卡片均提供一键切换备选引擎与 **「Agent 安装提示词…」** 弹窗（内置完整 `gcenx/wine/wine-crossover` + Apple 官方免费 Game Porting Toolkit 安装指引，支持一键复制给本机 AI Agent 与「我已装好，立即复检」）。

## v2.17.0 - 2026-12-06 - 原生打包版客户端（QAGM HTTP 分发 + CrossOver 高性能跑测）

- **原生打包版客户端（`Resources/launcher/xyy_launcher.py` / `Sources/LauncherClient.swift` / `Sources/Views/LauncherView.swift`，`⌘7`）**：
  - **零硬编码对接 QAGM HTTP 分发服务**：运行时动态读取工作区 `client/dev/tools/qagm/Build/launcher.conf`，完整兼容 `branches.json` / `latest.json` / `versions.json` / `manifest.tsv` / `diff-r*.tsv` 协议，无需安装 `svn`，且无 `.svn` 双倍硬盘冗余。
  - **智能合并 Range 流式直写**：按 256 KB 间隙自动合并同一包内有效文件区间，6 路 `HTTP/1.1 Keep-Alive` 并发流式落盘并逐文件 SHA-256 原子替换，自动跳过历史包碎片死字节（20 GB 级包体无需囤积临时 `.pack`，中断后下次自动校验复用续传）。
  - **全链路运维与空间管理**：提供实时线性进度条（阶段、百分比、GB/MB、瞬时 MB/s、ETA、当前文件与唯一中止入口）、SHA-256 校验与 HTTP Range 按需修复、带路径安全校验与二次确认的「清空释放空间」功能（默认存放于本机非 iCloud 路径 `~/Games/XYY_Client_Builds`）。
  - **CrossOver Apple Silicon 最高性能档位跑测**：自动初始化独立 `win11_64` 容器 `XYY_Client`，默认配置 `D3DMetal` + `MetalFX` + `MSync` + `Rosetta AVX2` + `RetinaMode=N` + 标准 16:9 分辨率（含 `visibleFrame` 等比防压扁保护与 1.5 秒早期闪退日志回显），并支持容器内 `Player.log` 直查与强杀。
  - **精简 macOS 原生 UX**：顶栏唯一智能拉取/更新按钮与启动按钮，低频维护项统一收口至 `···` 菜单，右侧高级容器参数折叠展示，日志抽屉空闲折叠、执行时自动展开。
- **主窗口样式修复（`Sources/Views/MainWindow.swift`）**：
  - 将全局 `.buttonStyle(HIGPushButtonStyle())` 下沉到 `sidebar` 与 `detailContent` 内部，修复 `NavigationSplitView` 原生侧栏切换按钮出现双层边框的视觉问题。

## v2.16.1 - 2026-12-05 - PSP 锁服心跳续期修复与规范化代码签名

- **PSP 服务器锁服完整修复（`Resources/psp/xyy_psp.py` / `Sources/PspClient.swift` / `Sources/Views/PspView.swift`）**：
  - 锁标识对齐原版 `PSP_CS.exe` 的 `{p4user}_{hostname}@{ip}` 格式，并正确解析 `./lock-privsvr` 退出码 `1` 返回的实际占用者。
  - 新增 `lock-renew` 轻量续锁子命令与 **15 秒静默心跳续期**（复用 OpenSSH `ControlMaster` 维持服务端 30 秒租约，不打断进行中的上传/更新任务）；普通状态刷新回读真实 `lockfile` 剩余时长，断开/切服自动释放本机锁。
  - 顶栏副标题与状态胶囊明确区分「已锁服 · 自动续期」「已被 `<占用者>` 锁定」「未锁服」，锁服被拒时弹出错误提示而非误报连接成功。
- **修复构建脚本签名静默失败（`build.sh`）**：
  - 改为在 `/tmp` 干净目录用 `ditto --norsrc` 与 `xattr -cr` 清除扩展属性后再执行 `codesign` 并强制 `codesign --verify --strict`，修复此前因扩展属性导致的静默签发失败（`Info.plist=not bound` / `linker-signed`），确保 macOS Sequoia 本地网络权限可正确绑定至 `local.tools.xyy-mac-helper`。

## v2.16.0 - 2026-12-04 - 原生 PSP 服务器版本工具、原生 QA 御令台、提交工具拉新重构与全局 HIG 悬浮体验

- **原生 PSP 服务器版本工具（`Resources/psp/xyy_psp.py` / `Sources/PspClient.swift` / `Sources/Views/PspView.swift`，`⌘6` + 独立置顶窗）**：
  - 摆脱 CrossOver/Wine，纯 Python 标准库封装 macOS 原生 OpenSSH `ControlMaster` 复用连接与 `SSH_ASKPASS` 安全鉴权，运行时动态读取工作区 `Server.xml` / `Command.xml` / `ButtonCfg.xml` / `ResPathCfg.xml` / `OtherCfg.xml` / `PspCfg.xml` / `version.cnf`。
  - 覆盖选服锁服、服务启停与暴力启停、纯 Python 地形 `split → combine` 合并、结构校验、MD5（含 XML `time_stamp` 去噪）增量 `tar.gz` 上传热更/重启、版本更新（Trunk/Branch/Res 分类、不删档/删档/自动上传/热更新）、角色存档拷贝粘贴、服时间调整、日志备份、清库、动态命令按钮与自定义 Shell 终端（全部高危操作带二次确认与本地审计日志）。
- **原生 QA 御令台 QAGM（`Sources/QagmClient.swift` / `Sources/Views/QagmView.swift` / `Sources/Views/QagmInspectorsView.swift`，`⌘5` + 独立置顶窗）**：
  - 无代理直连本地 Unity `Summer.QAGM`（自动探查 `bridge.json` 与 `8790–8799`）并动态识别工作区共享库（ShareServer），实现 GM 指令、战斗调试（含 `/battle/state`）、NPC/GOAP、任务 600ms 实时轮询与真实完成、传送书签、800ms 实体监控与 Verb 日志、账号时间与 Wwise 静音 7 大模块。
  - `Info.plist` 补齐 `NSLocalNetworkUsageDescription` 本地网络权限声明，并针对 macOS 本地网络拦截提供清晰提示与一键跳转系统设置。
- **提交工具拉新与 TAPD 体验修复（`Resources/submit/xyy_submit.py` / `Sources/SubmitTool.swift` / `Sources/Views/SubmitView.swift`）**：
  - 「同步更新」升级为分路径无超时流式拉新，结构化解析本地修改/可写/已检出冲突文件供二次勾选；新增 `sync-force-files` 精准单文件 Force Get（支持**直接覆盖不备份**与**备份并覆盖**双选项，自动保护已检出文件）及「保留修改并移入 CL」。
  - 修复详情区 `Pending CL` / NPC / 任务列表使用 `.listStyle(.sidebar)` 导致的深灰底色问题。
  - 「关联 TAPD」由追加拼接改为直接替换当前 CL 描述，防止重复关联堆叠多条记录。
- **全应用 Apple macOS HIG 悬浮反馈体系（`Sources/Views/Design.swift` / `Sources/App.swift` / 全视图）**：
  - 新增 `HIGPushButtonStyle`、`HIGProminentButtonStyle`、`HIGIconButtonStyle`、`.higHoverRow` 与 `.higHoverCard`，升级 `HIGSegmentBar`、`DangerButton`、`MiniButton` 与 `HIGSearchField`，让全工作台所有按钮、侧栏、列表行与卡片具备自适应浅/深色的克制悬浮与按压反馈。

## v2.14.1 - 2026-12-03 - Mac 适配 6 模块分组管理与公开仓库发布脱敏

- **「Mac 适配」分页重构（`Sources/FilePatcher.swift` / `Sources/Views/SettingsWindow.swift`）**：
  - 将 5 个 Metal 运行时脚本与 5 个补丁包（21 个文件 / 38 处规则）按真实模块归类展示：Metal 运行时脚本、体积云 Metal 着色器、BinTools 导表工具、编辑器与 P4 工具链、Wwise 音频系统、Unity MCP 集成。
  - 主操作按钮置顶至页面顶栏，新增搜索框、状态分段筛选（`全部` / `待处理` / `运行时脚本` / `工程补丁`）与模块智能默认折叠（异常自动展开、全部就绪自动收起）。
- **公开仓库脱敏**：`xyy_submit.py` 与 `xyy_exporter.py` 移除个人工作区路径、CheckServer API Key 与内网地址硬编码，改为运行时从本地工作区动态解析；`.gitignore` 排除 `Resources/bincmd/`，缺省时支持自动调用本地 `dotnet build`。

## v2.14.0 - 2026-12-03 - Apple macOS HIG 单窗工作台重构

- **统一 `NavigationSplitView` 工作台（`Sources/App.swift` / `Sources/Views/MainWindow.swift`）**：将原有 5 个分散窗口收敛为「总览 / 导表工具 / 提交工具 / TAPD 看板 / Mac 适配 / 设置」两栏工作台与独立置顶「TAPD 浮窗」，支持 `⌘1`–`⌘5` 与 `⌘,` 快捷键并在切换栏目时保持 CL 草稿与搜索状态。
- **统一 HIG 原子组件（`Sources/Views/Design.swift`）**：新增 `HIGPageHeader`、`HIGSegmentBar`、`HIGSearchField`、`HIGEmptyState`、`HIGActionFooter` 与 `HIGSettingRow`，收敛总览 `ServicesCard`、可折叠 `LogCard`、`ExporterView` / `SubmitView` 下拉菜单与日志抽屉。

## v2.13.0 - 2026-12-03 - 原生 Mac 版 TAPD 看板与 P4 提交关联

- **TAPD OAuth 2.0 PKCE + MCP 客户端（`Sources/TapdClient.swift` / `Sources/Views/TapdWidgetView.swift`）**：移植并增强原生桌面看板，支持浏览器一键授权、拉取本人 Story / Task / Bug、一键开始/完成改状态、一键复制 `[STORY/BUG id] 标题 entry_type:... entry_id:...`、置顶透明浮窗与提交工具内联「关联 TAPD」选择弹窗。

## v2.12.0 - 2026-12-03 - 灵枢 · 原生提交工具（SubmitTool）

- 新增零依赖原生提交引擎（`Resources/submit/xyy_submit.py`）与界面（`Sources/SubmitTool.swift` / `Sources/Views/SubmitView.swift`）：对接 CheckServer 预检规则与 Jenkins 日志链接、执行一致性守卫与 Shelve 备份、支持对比入库（Reconcile）与预设同步更新。

## v2.10.0 – v2.11.7 - 2026-12-03 - 灵枢 · 原生 Mac 导表工具与 BinTools 常驻监听

- 新增原生导表引擎（`Resources/exporter/xyy_exporter.py`）、`xyy-export` CLI、`xyy-export-mcp` MCP 服务（`Resources/exporter/mcp_server.py`）与图形界面（`Sources/Exporter.swift` / `Sources/Views/ExporterView.swift`），含大表导出零公式小表、P4 checkout、实时防抖 BinTools Watch 与全量复检修复（`Resources/patches/bintools_macos.json`）。

## v2.9.6 - 2026-12-03 - 零功能阉割性能优化：日志/配置 mtime 缓存与菜单栏实时保鲜

- **零功能退化保证**：恢复窗口收起后对 `refreshProcessList()` 的后台同步（~9s），并实现 `NSMenuDelegate.menuWillOpen` 与 `showWindow` / `reopen` 时的 `refreshOnReveal()`，保证菜单栏「结束 Unity Editor / Hub」按钮及主窗口状态随时最新、零滞后。
- **消灭高频外部子进程与正则开销（`Sources/Watchdog.swift`）**：`tailLog` 改为基于 `(modificationDate, size)` 缓存的纯 Swift `FileHandle` 尾部读取（不再每 3 秒 fork `/usr/bin/tail`）；`currentRunningConfig` 增加 `(mtime, size)` 缓存，仅在脚本变更时重新正则解析。

## v2.9.5 - 2026-12-03 - 消除主窗口 SwiftUI 空转与后台轮询高 CPU（18% → <1%）

### 根因定位

- **主窗口脉冲动画持续触发 SwiftUI 布局重算**：`StatusDot` 在 `MainWindow` 使用 `.animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: phase)` 搭配 `scaleEffect`，主窗口停留桌面期间每帧触发 `NSHostingView.layout()` / `AttributeGraph` 更新并推高 `WindowServer`，导致 App 常驻占用 `15.6~18.5% CPU`。
- **后台轮询无差异判重**：`refreshWatchdog()` / `refreshInjector()` 每 3 秒无条件写回 `@Published` 属性与 `busy` 集合，带动整棵 SwiftUI 视图树和 `AppDelegate.updateMenu()` 重复重绘菜单栏图标；关闭主窗口到菜单栏后仍在每 3 秒执行 `pgrep` 扫描。

### 修复

- **`Sources/Views/Design.swift`**：移除 `StatusDot` 的 `repeatForever` 动画，改为静态半透明光晕，消除每帧 SwiftUI 布局与层合成重排。
- **`Sources/AppState.swift`**：为 `refreshWatchdog`、`refreshInjector` 增加 `silent` 后台模式与字段级 `!=` 判重，无变化时不触发 `@Published` 通知；关闭主窗口到菜单栏后自动暂停 `refreshProcessList` 与 `refreshInjector`，仅每 ~15 秒静默核一次 Watchdog 状态。
- **`Sources/App.swift`**：`AppDelegate.updateMenu()` 缓存 `lastIconState` 与菜单项标题，仅在状态实际变化时重绘菜单栏图标与标题。

## v2.9.4 - 2026-12-03 - 修复 macOS Unity MCP 无法启动并新增 Antigravity 一键部署

### 根因定位

- **默认启动方式限 Windows**：`McpIntegrationWindow` 默认选中 `EXE（win-x64 自包含）`（`McpServer.exe`），在 macOS 上点击「启动」会直接被 `TryResolveServerExecutable` 拦截，错误仅写入「高级 > 日志」，概览页看似无响应。
- **GUI Unity 找不到 `dotnet`**：即使切回 DLL 模式，macOS GUI App 继承的 `PATH` 不包含 `/Users/<user>/.local/bin`、`~/.dotnet` 等常见安装路径，导致无法执行 `dotnet`。
- **`.NET 8` 严格版本校验**：`HasNet8Runtime()` 硬性要求 `Microsoft.NETCore.App 8.x`，本机仅安装 `.NET 10.0.5` 时直接拒绝启动；且拉起 `net8` 版 `McpServer.dll` 时未传 `DOTNET_ROLL_FORWARD=Major`。

### 修复

- **Unity MCP macOS 适配补丁（`Resources/patches/unity_mcp_macos.json`）**：
  - `McpIntegrationWindow.cs`：macOS 下默认且强制使用 DLL 模式；新增 `ResolveDotnetExecutable()` 按 `~/.local/bin/dotnet`、`/usr/local/share/dotnet/dotnet`、`/opt/homebrew/bin/dotnet`、`/usr/local/bin/dotnet`、`~/.dotnet/dotnet` 与 `PATH` 顺序探查；`HasNet8Runtime` 放宽为 `version.Major >= 8`；启动 `McpServer.dll` 时自动注入 `DOTNET_ROLL_FORWARD=Major`；新增 `Antigravity` 部署目标。
  - `McpCodeBuddyDeployment.cs`：新增 `AntigravityConfigPath`（`~/.gemini/config/mcp_config.json`）、`DeployToAntigravity()` 与 `BuildAntigravityMcpJson()`，支持在 `Window/UnityMCP/集成窗口` 一键部署 `tz-unity` 到 Antigravity。

## v2.9.3 - 2026-12-02 - 修复 macOS/Metal 体积云静止与转视角闪烁

### 根因定位

- **静止闪烁（WorldVDB 未加载分块越界与重投影 NaN 污染）**：
  - `WorldVDBCloudCore.hlsl`（`ResolvePrecomputeWorldVDBChunkAddr`）中未加载分块的 `chunk_buffer_id == -1`，原 `!any(half2(step(0, chunk_buffer_id), _PrecomputeWorldVDBChunkMaskAndOffsetBuffer[chunk_buffer_id * 4]))` 在 Metal 下仍会读取 `buffer[-4]` 越界垃圾值并绕过早退，导致未加载块读到随机密度/光照。
  - `VolumetricCloudsReprojection.hlsl`（`ClipCloudsToRegion`）在 3x3 邻域色差平坦（`extents == 0`）时触发 `0/0 = NaN` 或 `Inf`，进入 `0.95` 权重的时域历史缓冲后引发持久块状闪烁。
  - 内存锁定的 `CloudsDownSampleMode.Eight`（16 帧棋盘周期、每像素仅 4 个蓝噪声样本）叠加 `ghostingReduction` 进一步放大低频亮度噪点。
- **转视角全云明暗/颜色闪跳（ObjectVDB 光照图集全量失效）**：
  - 转动视角时只要任意一朵 `ObjectVDB` 云进出视锥侧平面，`ObjectVDBGpuManager.SelectInstances()` 返回 `true` → `UploadInstances()` 将偏移重置为 `-1` → `ObjectVDBLightingAtlas.PackSlots()` 检测到任意 `wordOffset` 变化即把所有可见槽位标记 `dirty = true; baked = false`。
  - 叠加 `Low` 档图集容量缩减与每帧 2 次烘焙预算，导致所有可见 3D ObjectVDB 云在预计算烘焙（12° 量化太阳光/LOD 网格/8-bit 朝天）与实时自阴影（6 步）之间反复切跳。

### 修复

- **HLSL 体积云 Metal 安全补丁（`Resources/patches/volumetric_clouds_metal.json`）**：
  - `WorldVDBCloudCore.hlsl`（`ResolvePrecomputeWorldVDBChunkAddr`）：补齐 `chunk_size`、`chunk_nums`、`chunk_id` 越界保护，`chunk_buffer_id < 0` 先行返回后再读 `MaskAndOffsetBuffer`，并校验 `mask > 0`、`offset0 >= 0`、`level_id ∈ [0,8]` 及 `local_id`/`local_id_ceil` 钳制。
  - `VolumetricCloudsReprojection.hlsl`（`ClipCloudsToRegion`）：为 `extents` 增加 `1e-6` 下限保护，并清洗非有限 `history` 值。
  - `VolumetricCloudsReproject.compute`：写入历史纹理前对 `finalColor` / `finalCloudDepth` 做 `isnan`/`isinf` 清洗与 `alpha` 饱和截断。
- **体积云运行时适配（`Resources/templates/MacGPUSafeGuard.cs`）**：
  - `EnforceCloudBudgetPreRender` 将 `downSampleMode` 从 `Eight` 调整为 `Quarter`（4 帧收敛 + 16 蓝噪声样本），消除时域噪点闪烁。
  - 强制内存态 `pre.objectVdbLightingEnable = false`，绕开转视角图集全量失效与烘焙/实时来回切换问题；同时将 ObjectVDB 实时光步保持在 `Mathf.Max(maxLightSteps, 8)` 并设置 `objectVdbShadowSampleInterval >= 2`。

## v2.9.2 - 2026-12-02 - 修复 macOS Wwise 音频无声、体积云高空穿云 Metal 挂死与 Watchdog v5 防误杀

### 根因定位

- Wwise 工程（`dev/design/wwise/wwise.wproj`）仅配置了 `Windows` 与 `Android` 两个平台，没有配置 `Mac` 平台，`GeneratedSoundBanks/Mac/` 与 `StreamingAssets/Audio/GeneratedSoundBanks/Mac/` 下没有任何 `.bnk` 文件（导致 `Init.bnk` 找不到、`persist_bank` / `boss101` / `env_sfx` / `ingame` 等加载全部报 `AK_FileNotFound`，所有音效与 BGM 无声）。
- `Windows` 平台的 SoundBank（`Media/*.wem` 经检查全量为 Vorbis `0xffff`，其余 Conversion Settings 也仅用 Vorbis/PCM/ADPCM，所用 DSP 仅 `AkTimeStretch` 且 Mac 侧已有 Universal `.bundle`）可被 macOS 原生 `AkSoundEngine.bundle` 直接解码加载。

### 修复

- **Wwise macOS 平台路径补丁（`Resources/patches/wwise_macos.json`）**：
  - `AkMacBasePathGetter.cs`：将 `DefaultPlatformName` 从 `"Mac"` 指向 `"Windows"`（使 `AkBasePathGetter` 与 `AkWwiseInitializationSettings.ActivePlatformSettings` 正确命中 `GeneratedSoundBanks/Windows` 与 `Windows.asset`）。
  - `AkMacBuildPreprocessor.cs`：将 `BuildTarget.StandaloneOSX` 的 `WwisePlatformName` 指向 `"Windows"`（使打包或手动复制 SoundBank 时同步复制 `Windows` 产物）。
  - `WWiseProxy.cs`：将 `BuildTarget.StandaloneOSX` 与 `RuntimePlatform.OSXEditor`/`OSXPlayer` 映射到 `"Windows"`。
- **体积云与看门狗加固（`Resources/patches/volumetric_clouds_metal.json` / `Resources/watchdog.sh.tmpl`）**：
  - `WorldVDBCloudCore.hlsl`（`SampleWorldVDBEmptySkipDistance`）与 `DensityPreMask.compute` 补齐 `_BaseShapeDim`/`_BaseShapeSize` 判界、`instanceStartIndex > 0u` 检查与 `min(..., 128u)` 上限，修复飞入云层后 UDF 跳步越界触发 Metal GPU 挂死（`metal::PrepareEndFrame()` 阻塞）。
  - `VolumetricCloudsRayMarch.hlsl`（`TraceVolumetricRay`）主循环增加单调硬上限 `guardIter` 与 `_SphereFarBakeTail` 前进下界，避免粗/精步回退死循环。
  - 修复 `watchdog.sh.tmpl` v3 在 macOS BSD `mktemp` 下因后缀 `.txt` 导致 `File exists` 警告的问题。
  - 修复 `watchdog.sh.tmpl` v4 在拦截/强杀 Play Mode 进程或无 Unity 进程时未清理残留 `heartbeat`/`playmode_state`，导致 Unity Hub 新拉起的编辑器在 2 秒后被误杀的问题。
  - 升级 `watchdog.sh.tmpl` 至 v5：Trigger 1 心跳阈值由 `10s` 放宽至 `30s`（编译期 `45s`），并加入采样期间 CPU 进度判定与 `90s` 硬上限，避免进图初期 11–20 秒正常同步资产加载被误判卡死。

## v2.9.1 - 2026-12-02 - 修复 Metal 体积云 GPU 死循环与首帧过载，默认恢复四层体积云

### 根因定位

1. **WorldVDB 越界读在 Metal 上引发 GPU 死循环**：`PrecomputeWorldVDBChunk.hlsl`（`SampleTriplinearDensityImpl4WithYRange`）与 `WorldVDBCloudCore.hlsl`（`SampleTriplinearDensityImpl4`）未对 `cell` 和 `_AbsorbIdxBuffer` / `_InstanceIndexBuffer` 做边界检查。DX11 越界返回 0，Metal 越界返回显存垃圾值，导致 `for (uint i = 0; i < cloudCount; i++)` 跑几十亿次卡死 GPU。
2. **ObjectVDB 天空光烘焙 CAS 死锁**：`VolumetricCloudsObjectVDBLighting.hlsl`（`ObjectVDBStoreSkyLighting`）用 `do { InterlockedCompareExchange(...); } while (original != expected);` 在 Metal 32-wide SIMDgroup 锁步执行下存在死锁风险。
3. **旧反射与首帧预算漏洞**：`VolumetricCloudsSystemRenderFeature.cloudsPrecomputeSettings` / `cloudsRayMarchingSettings` 是抽象基类上的 `internal` 字段，旧版 `BindingFlags.Public` 反射恒返回 `null`；且仅在 120/300 帧补压，导致进图第 1 帧仍按高档 `128³×60` + `1GB` 池派发到 Metal。
4. **P4 `@` 路径转义缺失**：`UserPackages/com.unity.render-pipelines.universal@14.0.12/...` 含 `@` 字符，Perforce 将其识别为版本号分隔符，导致 `p4 edit` / `fstat` / `files` 失败。

### 修复

- **HLSL Metal 安全补丁（`Resources/patches/volumetric_clouds_metal.json`）**：
  - `PrecomputeWorldVDBChunk.hlsl` / `WorldVDBCloudCore.hlsl` 增加 `_BaseShapeDim` 纯算术边界裁剪 + `instanceStartIndex == 0u` 保护 + `cloudCount ≤ 128` 上限钳制（避开 Unity 2022.3 HLSLcc Metal 后端不支持 `StructuredBuffer.GetDimensions()` 导致的编译失败与管线死锁）。
  - `VolumetricCloudsObjectVDBLighting.hlsl` 将 8-bit lane 写入改为无锁 `InterlockedAnd` + `InterlockedOr`。
- **Perforce `@` 路径转义（`Sources/P4.swift`）**：对 `%` / `@` / `#` / `*` 做 Perforce 转义（`%40` 等），支持对 `UserPackages/...@14.0.12` 下的文件正常 `p4 edit` / `fstat` / `files`。
- **四层体积云默认恢复 + 渲染前强类型锁档（`MacGPUConfig.cs` / `MacGPUSafeGuard.cs`）**：
  - `disableVolumetricClouds` 默认改回 `false`，保留穹顶云、铺底云海、WorldVDB、ObjectVDB 四层视觉（另留 `disableWorldVdbOnly` 兜底）。
  - 改用 `FindField` 拿强类型配置对象，在 `ExitingEditMode` 与每帧 `OnBeginCameraRendering` 渲染前立即锁死低档分块（`32³` / 4m）、首帧 `loadPerFrame = 2`（自适应爬坡上限 8）、追踪 `1/8` 降采样、光步 `≤ 6`、ObjectVDB 烘焙 `≤ 2/帧`。
  - `EnforceCloudBudgetPreRender` 显式保证 `SetActive(true)` / `ConfigOff = false` / `pre.enable = true`，并在 `ExitingPlayMode` 域重载落盘前先行调用 `RestoreRenderAssets(false)` 防止 `urp_renderer.asset` 被写脏。

## v2.9.0 - 2026-12-02 - 根治 Mac Play Mode 周期性 1 秒卡顿与切窗假死

### 根因定位（FrameTrace CSV + Editor.log + watchdog 实测）

1. **每 4.42 秒固定掉帧 1 秒（占墙钟时间 ~25–30%）**：`watchdog.sh` 在 Unity 健康运行时每隔 3 秒无条件执行 `/usr/bin/sample <pid> 1 1`（1ms 间隔挂起/恢复全进程 100+ 线程持续 1 秒 + 符号化 ~0.42s），直接把所有 PlayerLoop 阶段同步拉长 8–10 倍。同时 `extract_signature()` 误匹配了 `Binary Images:` 中的 `Metal` 字符串；`MacGPUSafeGuard.cs` 的 `StartHeartbeat()` 因 `ExitingEditMode` 时 `Application.isPlaying == false` 从未启动且未写 `"playmode"` 状态；App 升级后遇到运行中的旧 `watchdog.sh` 会跳过重新渲染。
2. **切窗回 Unity 卡死 1–4 秒**：Editor Play Mode 期间未禁止 `AssetDatabase.AutoRefresh`，从 QAGMPanel / 终端切回 Unity 时触发 18 万资产扫描（`RefreshV2`，经 ExFAT → 稀疏镜像 → APFS）。
3. **海量日志抓栈与去重开销**：大量 `[ClientSync]` / `[HitPipeline]` 普通日志在 Editor 下抓取全量调用栈并写盘；`DedupeLogHandler` 在被抑制时仍执行 `string.Join` 和 `string.Format`。
4. **Editor 运行时护栏与收尾**：Play 期间未做纯运行时限帧（`vSync=0, targetFps=-1`）、退出时未还原 `streamingMipmapsActive`、关闭体积云后仍会在 120/300 帧写预计算参数。

### 修复

- **Watchdog 零开销轮询（`Resources/watchdog.sh.tmpl`）**：健康轮询路径彻底移除 `/usr/bin/sample`，仅用 `pgrep`、`stat`、`xyy-pinfo` 和 `heartbeat` 判定；仅在 Play Mode 真正疑似卡死（心跳超时、日志+CPU 停滞、CPU 连续无增长）时按需采样一次诊断栈（`10ms` 间隔）；`extract_signature()` 在 `Binary Images:` 前截断；heartbeat 仅在 Play Mode 生效。
- **App 自动热升级运行中脚本（`Watchdog.swift` / `AppState.swift`）**：启动及激活时比对已安装的 `watchdog.sh`，过期时自动停旧起新。
- **Editor 流畅度与心跳修复（`MacGPUConfig.cs` / `MacGPUSafeGuard.cs`）**：
  - 新增 `disallowAutoRefreshInPlayMode`（默认 true）：Play Mode 期间调用 `AssetDatabase.DisallowAutoRefresh()`，退出/域重载/退出编辑器自动 `AllowAutoRefresh()`（带 `SessionState` 幂等锁）。
  - 新增 `disableInfoLogStackTraceOnMac`（默认 true）：Play 期间关闭 `LogType.Log` 调用栈捕获（保留 Warning/Error/Exception），退出还原。
  - 新增 `applyEditorTargetFrameRate`（默认 true）：Editor Play Mode 下使用纯运行时 `Application.targetFrameRate` 限帧（不改序列化 `vSyncCount`），退出还原。
  - 优化 `DedupeLogHandler` 避免抑制分支的 `string.Join` / 提前格式化；退出时还原 `streamingMipmapsActive`；关闭体积云时跳过 120/300 帧预计算降档。
  - 修复 `playmode_state`（`EnteredPlayMode` 写 `playmode`，退出还原 `editmode`）与主线程驱动的真实 `heartbeat`（`Update()` 每秒更新时间戳，后台线程每 2 秒落盘，退出删除 `heartbeat`）。

## v2.3.1 - 2026-11-30 - 注入状态以 P4 实际查询为准

### 问题（用户反馈）

主窗口显示「已同步 · CL 203484」，但 203484 早在实测时被删除，文件实际在 CL 241248；
设置页点刷新也不会变。原因：
- 「已同步」只比较了文件哈希，**从不问 P4**；CL 号显示的是设置里记的值，不是真实状态。
- 文件被挪出 CL、CL 被删除/提交，UI 都察觉不到——而"没进 CL 的文件下次 sync 会被删"恰恰是最需要提示的情况。

### 修复

- 每次比对同时 `p4 -ztag fstat`（带 `-vnet.maxwait=8`，服务器不响应时不卡 UI）。状态拆成两项：
  **内容**（一致 / n/5 一致）与 **P4**（CL xxx ✓ / n 个未纳入 P4 / 分散在多个 CL / 在 default CL / P4 未确认）。
- 设置页每个文件多一列 P4 状态；刷新时显示"正在向 P4 核实…"，结束后显示"核实于 HH:mm:ss"。
- 设置里记的 CL 跟随现实：文件都在某个 CL 时自动改为该 CL；注入前若记的 CL 已不存在，自动改用/新建。
- 文件内容一致但没进 CL 时，按钮变「补加到 CL」，主窗口红色横幅"下次 sync 会被清掉"。
- 后台：哈希每 9 秒、P4 每 27 秒核实一次；注入后立刻核实。

### 验证

- 设置里写入过期的 203484、并把 2 个文件 `p4 revert -k` 出 CL → 启动后：CL 自动纠正为 241248，
  主窗口红色横幅 + 「2 个未纳入 P4」。补加后无需点击，自动恢复为「内容一致 · CL 241248 ✓」。

## v2.3.0 - 2026-11-30 - 按"同事首次使用"路径完整实测并修复

### 实测流程

删 App 配置（含旧 bundle 域）→ revert 注入 CL → `p4 clean` 整个 `client/unity`
（工程文件恢复 P4 默认只读）→ 打开 App → 注入 → 打开 Unity → Play 90 秒 → 退出。
结果：编译 0 错误、Metal 丢 draw 0 次、无崩溃、渲染资产与 depot 一致。

### 实测中发现并修复

1. **`.meta` 不归 App 管** → 每台机器 Unity 导入时随机生成 GUID，同事之间 GUID 不同。
   现在 6 个 `.meta`（5 个脚本 + `Performance.meta`）固定在 App 模板里，与脚本一起注入并 `p4 add`。
2. **新同事没有 CL 就无法注入**（按钮被禁用）。现在 CL 为空时自动找描述含「Mac 适配」的 pending CL，
   没有就新建一个（只建不提交），并回填到设置里。
3. **新同事首次打开所有路径为空**。新增自动探测：`p4 set` → P4PORT/CLIENT/USER；`p4 -ztag info`
   的 clientRoot → `client/unity`；`ProjectVersion.txt` → 匹配的 Unity（Hub 安装优先）。只填空字段。
4. **退出 Play 后 `urp_renderer.asset` 被写盘（52 行）**。根因是项目自己的 `GraphicsSettingsController`
   在 Play 中按玩家存档档位调用 `ApplyQualityLevel`，与本工具无关；但同事会以为是工具改的。
   新增 Editor 护栏：进 Play 前给 URP asset / RendererData / RendererFeature 拍 JSON 快照，
   回到 Edit 后原样写回并清 dirty。
   - 第一版把快照放静态字段，进出 Play 的 domain reload 会清空 → 无效（实测仍被写盘）。
     改存 `SessionState` + `GlobalObjectId`，并在 reload 后的 `delayCall` 与 `quitting` 再兜底一次。
   - 复测：日志 "Play 期间有 4 个渲染资产被项目画质系统改动，已还原"，`p4 diff` 为空。
5. **注入写入在部分卷上失败**：`.atomic` 的替换步骤在外置 APFS 卷上报错。改为先原子写、失败退普通写，
   只读文件先补写权限。
6. **"刷新没反应"**：比对进行中再点刷新会被直接丢弃；静态清单的初值是"缺模板"。
   现在排队补做最后一次刷新、显示"比对于 HH:mm:ss"，后台每 9 秒自动比对。
7. 注入结果里 `Performance.meta` 被每个文件重复报告一次，已去重。

### 实测中观察到、但不属于本工具的问题

- 某些场景里 NodeCanvas 行为树每帧报 `[Collections]读取 DataUnion 数据时检测到类型不匹配：存储类型=obj，请求类型=int`
  （90 秒 5.3 万次，带完整调用栈），日志 150 万行、帧率从 ~200 掉到 25。是游戏逻辑问题，Windows 上同样存在。

## v2.2.0 - 2026-11-30 - UI/UX 重做；修复卡死监控在受限宿主下失效

### 新界面

- **主窗口 = 仪表盘**：顶部一句话总状态（受保护 / Unity 在跑但监控没开 / 脚本需要重新注入 /
  刚拦下一次卡死），下面两张并排卡片「卡死监控」「Unity 进程」，再是「Mac 渲染适配」摘要
  （一眼看到保留了什么、丢了什么），最后是日志台。
- **Unity 进程卡**：结构化显示 Editor / Hub / 导入进程（pid + 工程名），不再是 ps 原文 dump；
  结束按钮为红色描边小按钮 + **二次确认**，以前一点就杀。
- **日志台**：时间戳淡显（去掉年份），kill 标红、启停用强调色，"edit mode, skip" 这种正常行为降为灰色；
  manual kill 的多 pid 续行合并为一行；自动滚到最新；复制 / 在 Finder 中显示。
- **设置 = 侧边栏五组**：渲染适配 / Unity / Perforce / 清理 / 关于与更新，需要处理的分组带小点。
  注入列表每个文件带用途说明与状态标签（一致 / 有差异 / 未注入）；清理页大号字显示可回收体积，
  删除全部需确认。
- 菜单栏菜单中文化；用 tag 而不是标题查找菜单项（以前标题变成 "Checking…" 后就找不到了）；
  菜单里结束进程也有确认框，无 Unity 运行时自动置灰。
- 统一设计令牌（`Design.swift`）：卡片、状态点、Pill、危险按钮、键值行；浅/深色都验证过。

### 改 UI 过程中挖出的真问题

1. **卡死监控实际不会触发**：watchdog 用 `ps -axo` 找 Unity、用 `ps -o time=` 读 CPU 时间。
   `/bin/ps`、`/usr/bin/top` 是 setuid/restricted 二进制，从受限宿主派生时被拒
   （日志里一直有 `/bin/ps: Operation not permitted`）→ 找不到 pid、CPU 时间为空 → 永远判不成冻结。
   修复：进程查找改 `pgrep -fl`；CPU 时间用新打进包的 `xyy-pinfo`（`proc_pidinfo`，同用户可查）。
   实测：找到 pid 90538（正确排除导入进程），CPU 时间 2 秒内在增长。
2. **改名后心跳路径断了**：watchdog/kill 脚本与 Unity 里的 `MacGPUSafeGuard.cs` 还写死
   `~/Library/Application Support/MacGPUSafeGuard/heartbeat`，App 数据目录已迁到 `XYY_Mac_Helper`。
   三方统一到新目录。
3. **快照清理显示 0**：`SnapshotManager` 硬编码旧目录；实际有 264MB。改为跟随 `AppPaths`。
4. **自动更新装不上**：安装脚本还在找 `GpuSafeGuard.app`，更新缓存也写旧目录。已改。
5. 注入结果文案：之前把"已在 CL 中"误报成"untracked, not added to P4"，并把已打开的文件也列为新加入。

## v2.1.0 - 2026-11-30 - 改名为 XYY_Mac_Helper；砍掉 SceneGuard 三条通道

### 为什么砍

`SceneGuard` 是 v1 时期针对"Mac SceneView 全白/全黑"的**绕行方案**：它在
`endCameraRendering` 里接管 SceneView 的绘制（clear → 程序化天空 → lit overlay →
DrawRenderers → Gizmos → Submit），本质是给编辑器画一层替代画面。
`SceneGuard Tools` 是当时定位黑屏用的三个一次性脚本（管线 trace、Game vs Scene 对比、
一键关掉所有 RendererFeature）。

现在 v2 的修复路径完全在运行时（Metal buffer 兜底 + 画质档位 + 帧率），
Scene 本身已经正常，这三条通道只剩风险（接管 SceneView 渲染、一次性诊断脚本误开）和维护成本。
→ 全部删除，包括 `Resources/scene-guard*`、`Resources/patches`、`PatchInjector`。

同样删掉 `Project Patches` 通道：它是为"必须改工程自有文件"准备的，但 v2 全程运行时修复，
manifest 一直是空的，没有存在意义的空壳不如不要。

### 改名

- `GpuSafeGuard` → **`XYY_Mac_Helper`**（bundle: `local.tools.xyy-mac-helper`，
  产物 `XYY_Mac_Helper.app`，窗口标题、菜单项、更新器 UA / 资产名一并改）
- 数据目录 `~/Library/Application Support/MacGPUSafeGuard` → `.../XYY_Mac_Helper`，
  首次以新名字启动会**整目录迁移**（watchdog 脚本、264MB 快照、更新缓存都跟着走）
- UserDefaults `gsg.*` → `xyy.*`，且必须**跨 bundle 域**迁移
  （改名后新域里读不到老域的 key，需显式 `UserDefaults(suiteName: "local.tools.gpusafeguard")`）；
  迁移放在 `App.init()` 里、在 `AppState()` 之前执行，否则 @Published 初值先把空值读进去了。

### 结果

- Settings 只剩：Mac Render Adapt（单通道）+ Snapshot Cleanup + Unity Tmp Cleanup
- 注入仍是 5 个 `.cs`，P4 里 11 条 opened for add 不变

## v2.0.3 - 2026-11-30 - 更新检查不再被过期 token 打挂；Settings 段序修正

### 实测到的问题

1. 一开窗口就挂一条红字 `API error: exit 56`。
   原因：`githubToken()` 从 Keychain 读 `github.com` 的 internet-password，
   那是个**早已撤销的 ghp_ token**（实测 401）。带上它反而让 GitHub 直接重置连接，
   比匿名请求更糟 —— 而公开仓库的 release 根本不需要鉴权。
2. Settings 里 **4. Project Patches 被插到了 3. SceneGuard Tools 前面**。
3. README 写 `watchdog.sh --start`，脚本只认 `start`。

### 改动

- `Updater.githubToken()`：优先 `gh auth token`（跟随 gh 登录刷新），
  其次 Keychain；两者都要过格式校验（前缀/长度/无空白），过期 token 直接丢弃。
- `Updater.check()`：**先匿名请求**，只有失败且拿到有效 token 才重试带鉴权；
  401/403 单独给"凭据被拒"的提示。
- 错误文案人话化：curl 6/7/28/35/56/22 分别翻译成 DNS/连不上/超时/TLS/连接重置/HTTP 错误，
  不再把 `exit 56` 甩给用户。
- 启动时的检查失败**静默**（`.idle`），只在用户主动点检查时显示错误；
  标题栏加 "Check for Updates" 按钮，错误态带 Retry。
- Settings 段序改回 1 → 2 → 3 → 4。
- `watchdog.sh.tmpl` 支持 `--start/--stop/--status`，与 README 一致。

- `Watchdog.status()` 改为**以 pid 文件 + kill(0) 为准**：从 LaunchServices（双击/`open`）启动时
  子进程 stdout 有时拿不到，之前会把状态误显示成 `(no output)`；脚本输出只作为兜底。

### 验证

- watchdog 全链路实跑：`start → pid=16421 → status running=true → stop → running=false`。
- `Watchdog.status()` 在 `open` 启动与终端启动两种方式下都返回 `watchdog not running`。
- `Updater.check()` 实跑：无错误，解析到 latest release 与 zip 下载地址。
- `Updater.download()` 实跑：663KB zip 正常下载并解压出 `GpuSafeGuard.app`。
- `watchdog.sh --status` / `status` 两种写法都返回 `watchdog not running`。
- `P4Manager.readEnv()` / `listPendingChangelists()` 实跑：识别 1 个 pending CL（203484 ★）。
- Settings 离屏渲染：段序 1/2/3/4 正确，无裁切。

## v2.0.2 - 2026-11-30 - 注入物必须进 P4（否则一次同步就没了）+ 清理历史死 CL

### 为什么必须 checkout

注入文件虽然真源在本仓库，但**只躺在工作区、不进 P4 的文件，一次干净同步 / clean 就消失**。
所以 Apply 时变为：

- 新文件：写入 → `p4 add -c <CL>`（只 opened for add，**永不 submit**）
- 已跟踪文件：`p4 edit`（checkout）→ 覆盖
- 收尾再扫一遍所有产物，把"已存在但还没进 P4"的补齐 ——
  尤其是 **Unity 导入后才生成的 `.cs.meta`**。缺 `.meta` 会让下次同步重新生成 GUID，
  场景/预制体引用全断。
- 目录 meta（`Assets/scripts/Performance.meta`）同样纳入。

### 清理历史死条目

- CL 203484 原有 15 条，其中 **11 条指向磁盘上已不存在的文件**（SceneGuard 9 条 +
  `RuntimePerfSampler.cs` 2 条，都被一次同步清掉了）。全部 revert。
- CL 217682（QAGMForMac，7 条）与 CL 193907（后台编译工具，5 条）**文件同样全都不存在**，
  且备份里也找不到内容，已 revert 并删除空 CL。
- 最终只剩一个 pending CL：**203484 `[Mac 适配] GpuSafeGuard`，11 条**
  = 5 个 `.cs` + 5 个 `.cs.meta` + `Performance.meta`。

### 实测

- 把 5 个文件从 CL 撤出并删除（模拟干净同步）→ 跑 Apply →
  自动写回并 `opened for add: 5 个 .cs + Performance.meta`；
  Unity 导入生成 `.cs.meta` 后再跑一次 → 5 个 meta 一并 opened for add。CL 收敛到 11 条。

## v2.0.1 - 2026-11-30 - 实机验证后的关键修正：Editor 里绝不改序列化资产

### 实测发现（本地 Unity 2022.3.62f2c1 / M5 Pro / Metal 真跑）

1. **v2.0.0 会在 Editor 里污染工程资产**。`ApplyQualityLevel` / `SetActive` / `asset.renderScale`
   改的都是**资产里的序列化字段**，Unity 退出 Play 时会写回磁盘：
   实测 `Assets/Settings/urp_renderer.asset` 被改动 **88 行**，
   包括把 `[Engine]GPU Particle`、`ParticleCloudRendererFeature` 的 `m_Active` 改成 0、
   体积云采样步数降档、`m_RenderScale` 变成 0.85。这跟 v1 被诟病的行为是同一类问题。
   → 已从 P4 `#98` 取回原文件整份还原（sha256 一致）。

2. **修正**：新增 `MacGPUConfig.allowEditorSerializedMutation`（默认 **false**）。
   Editor 下只跑纯运行时项（Metal buffer 兜底、日志、报告）；
   画质封顶 / RenderScale / perObjectShadow / VSync / 相机 HDR / 自适应降档 / MagicaCloth 隔离
   全部只在 **Player 打包版** 或显式打开该开关时执行。

3. **Metal 丢 draw 的根因在真机上得到证实**：Play 首帧兜底绑定了 9 个名字，
   其中 `g_VoxelProbeBuffer` 引擎确实从未绑定；整场 `requires a ComputeBuffer` 计数为 **0**
   （改前 8 月日志里是数百条，Stone/Terrain/Grass/Trunk/Deferred 全在被丢）。
   同时 `_GrassWorldMatrix` / `_GrassBladeStateMain` 等 global 在相机开始渲染时也是空的。

4. **一次 Editor 闪退的归因**（避免误判成渲染崩）：验证探针在 Play 中直接 `EditorApplication.Exit(0)`，
   崩溃报告显示 `Triggered by Thread: 6`，栈顶是 `AkSoundEngine → CAkAudioMgr::Perform →
   JobManager_dispatchMultiple`，主线程在 `exit() → __cxa_finalize_ranges → ~CategorizedAssets`。
   全报告无任何 Metal / GfxDevice 栈帧 —— 是关闭期 Wwise 音频线程竞态，
   由"Play 中强行退出"触发，与渲染适配无关。探针已删除。

### 附带修正

- 画质报告去重（`VSync=...` 不再每次维护都追加一条）。
- "Editor 下跳过"提示只打一次。

## v2.0.0 - 2026-11-30 - Mac 渲染适配重做（按根因，不整体降级）

### 背景

v1 的 PlayMode 保护靠一张 RendererFeature 黑名单：SSGI / SSR / 体积云 / 体积光 / 海面 /
雾 / 天空 / SSS / GTAO / 接触阴影 / 材质云 / FFT 全部 `SetActive(false)`，
并且会把 `m_Active=0` 写进 `urp_renderer.asset`。结果是画面整体掉一个世代、
"世界几何全没"、以及靠 dummy ComputeBuffer 兜底引入的崩溃级花屏。
本次按 2026-11-30 版 `EcoEngine.Runtime.dll` 反编译重做。

### 根因（已定位并写进代码注释）

- **Metal 丢 draw**：shader 声明了 StructuredBuffer 但槽位为空时，Metal 会整段丢弃 draw
  （DX11 数 0 照画）。`ReflectionProbesProcessCore.UploadProbesBufferData()` 在
  体素探针数组为空时调 `AllocPipelineCB(count=0)` 直接抛异常，
  `BindProbesGlobals()` 没跑到 → `g_VoxelProbeBuffer` 从未绑定 →
  所有走 TC 光照的 shader（Stone/Terrain/Grass/Trunk/Water/Hair/Cloth…）按视角消失。
  引擎新版已自己给 MultiLight cluster buffer 加了 dummy，但体素探针这条路没修。
- **v1 的 dummy 为什么崩**：它在 `beginContextRendering` 无条件覆盖
  `g_VoxelLightBuffer` / `_GrassWorldMatrix` 等**引擎已经绑了真数据**的槽位，
  1 元素 dummy 被当 instance/indirect 读 → GPU 花屏。
- **VG**：项目 2026-11-30 版已把 `[Engine] Virtual Geometry` / `[Engine] Impostor` /
  `m_EnableAPV` 关掉，v1 的 `restoreVirtualGeometryInPlay` 反而会强行打开。
- **MagicaCloth2 没有 GPU 路径**（纯 CPU/Burst），把它整体隔离并不能修任何 Metal 问题。

### 改动

- 新增 `MacMetalBufferGuard.cs`：只对"引擎条件绑定 + raster 侧真读"的 buffer 名挂
  零填充兜底（默认 4096 元素），**引擎有真 buffer 时绝不覆盖**，引擎补绑后自动让出。
  名单不含粒子/拖尾（`_MPA*` / `_MTR*` / `_DrawPositions`，那是 per-material 绑定）。
- 新增 `MacQualityProfile.cs`：改走项目自带 `IGraphicQualitySetting.ApplyQualityLevel`，
  按档位降参而不是关 feature；只在内存改，退出 Play 还原，永不写盘。
  只丢弃红线允许的粒子类 feature（GPU Particle / ParticleCloud）。
- 重写 `MacGPUSafeGuard.cs`：
  - 删除黑名单、删除关全局 OcclusionCulling / HiZ、删除冻结 GPU instancing
    `BoundsCheckCode`、删除改 BigWorld 分块剔除。
  - 删除每帧反射扫程序集与 `Resources.FindObjectsOfTypeAll<GameObject>()`。
  - MagicaCloth 默认保留，用官方 `SetSimulationFrequency` /
    `SetMaxSimulationCountPerFrame` 削 CPU 尖峰；隔离改为 opt-in。
  - 自适应渲染比例：只在连续慢帧后降 **一档**，有下限、有次数上限，
    不再出现 v1 那种一个会话从 0.9 连降到 0.5。
  - VG 投影修复 pass 只在项目真的启用 VG 时注入。
  - Play 时写一份 `~/Library/Application Support/MacGPUSafeGuard/last_apply.txt` 对账。
- `MacGPUConfig.cs` 重写为档位封顶 + 修复开关（不再是 feature 黑名单表）。
- App：注入通道 1 更名 **Mac Render Adapt**，注入 5 个文件；版本 1.8.9 → 2.0.0。

### 所有权与 P4 策略（本次明确）

- **注入物归 App 自己的仓库**（`RyanJC0416/MacGPUSafeGuardOnUnity`）：`Resources/templates/` 是
  这些 `.cs` 的唯一真源，工程里的 `Assets/scripts/Performance/*.cs` 只是 App 写出来的副本。
- **App 对 P4 只做 checkout**（`p4 edit`），永不 `submit` / `add`：
  - 新文件：直接写入，保持 untracked（不再自动 `p4 add`）
  - 已有文件：先 `p4 files -e` 判定是否跟踪，跟踪才 `p4 edit` 再覆盖
- **需要修改工程自有文件时（例如引擎包里的 `.hlsl`）**，不手工改，走新增的
  **4. Project Patches** 通道：`Resources/patches/manifest.json` + 补丁载荷，
  以 `// >>> MacGPUSafeGuard patch:<id> begin/end` 标记块注入，幂等、可回滚（Revert），
  锚点缺失时报错而不是盲插。当前 manifest 为空（v2.0.0 没有改动工程自有文件）。

### 编译期修正（本轮实测发现）

- `MacQualityProfile.cs`：删掉 `using UnityEngine.Rendering.Universal;` ——
  本项目的运行时 `Assembly-CSharp` 只引用 `EcoEngine.Runtime`，**不引用**
  `Unity.RenderPipelines.Universal.Runtime`（只有 Editor 程序集才引用）。留着这行会让 Player 构建编不过。
- `MacGPUSafeGuard.cs`：`using MagicaCloth2;` 移到 `#if UNITY_EDITOR` 外面 ——
  MagicaClothV2 是 autoReferenced 运行时程序集，v1 把它关在 Editor 分支里，Player 构建会编不过。
- 验证方式：分别按 **Editor（含 UnityEditor/Unity.RenderPipelines.Universal.Runtime 引用，定义 UNITY_EDITOR）**
  与 **Player（不含上述引用）** 两种配置，对着工程真实的 `UnityEngine`、`EcoEngine.Runtime`、
  `Unity.RenderPipelines.Core.Runtime`、`MagicaClothV2` 程序集编译，均 0 error。

### 红线对照

| 红线 | 落法 |
|------|------|
| 渲染可丢 feature 但不能全降级 | 只丢 GPU Particle / ParticleCloud；SSGI 归零（屏幕空间光追类）；云/雾/海面/SSS/GTAO/接触阴影/平面反射/贴花全部保留，按档降参 |
| 不能导致 Metal 崩溃 | 兜底 buffer 只在引擎没绑时生效 + 零填充 + 按结构体 stride；不覆盖真 buffer；VSync/帧率限制避免 GPU 超时 |
| 性能尽量优化 | 去掉每帧反射与全场景扫描；云/雾/景深/AO 降档；渲染比例单向上调封顶 0.85 |
| 沿用 App 注入 | 沿用 GpuSafeGuard 三条 P4 通道，runtime 通道扩到 5 文件 |

## v1.8.9 - 2026-08-28 - Play HDR for character lighting and VFX

### 变更

- **Mac Play 默认打开 Game 相机 HDR**：关 HDR 时角色 Lit 打光会变成剪影，加法半透特效没有 tonemap 会裁成白片
- 与 Windows 同一套曝光/色调映射；不改主光、不改 TZEffect 混合
- Metal 带宽更高。若 GPU 超时，把 `MacGPUConfig.allowHDR` 改回 `false`

### 使用

1. 下载 `GpuSafeGuard.app.zip` 解压到 `/Applications/`
2. Settings → **Apply Mac GPU Safe Guard**（覆盖旧补丁）
3. 重开 Unity 再 Play，确认角色打光和半透特效

## v1.8.8 - 2026-08-28 - SceneGuard LDR overlay for Mac SceneView

### 变更

- **Scene 窗口不再全白/全黑**：Mac Metal 上原材质重画会爆白（烘焙集为空），只 `Submit` 则全黑
- 稳定路径改为 **LDR lit overlay**（灰面 + 方向光）+ 程序化浅蓝天空，Editor 启动自动启用
- 不再用 SceneGuard 假天空去采 HDR Nephele/Atmosphere（会洗成白）
- 用户已确认 Scene 可编辑；与 Windows 原材质/阴影仍有差距，这是降级编辑视图

### 使用

1. 下载 `GpuSafeGuard.app.zip` 解压到 `/Applications/`
2. Settings → **Apply SceneGuard**（覆盖旧补丁）
3. 重开 Unity，看 Scene 窗口应能看到灰盒几何和浅蓝天空

## v1.8.7 - 2026-08-28 - Main window Settings layout

### 变更

- Settings 改到窗口工具栏，去掉默认键盘焦点圈
- 主窗口内容顶对齐，拉高窗口时 Settings 不再被标题栏裁掉

## v1.8.6 - 2026-08-28 - Auto-update download retries

### 变更

- **自动更新**：下载失败时不再误报 `Unzip failed`（检查 curl 退出码、校验 zip、最多重试 3 次）
- v1.8.4 在 `github.com` 超时时 zip 根本没写到磁盘，却继续解压，所以提示找不到 `GpuSafeGuard_1.8.5.zip`

### 使用

1.8.4 / 1.8.5 仍是旧更新器。若应用内更新再失败，从 [Releases](https://github.com/RyanJC0416/MacGPUSafeGuardOnUnity/releases/tag/v1.8.6) 手动下载 zip 解压到 `/Applications/`。装上 1.8.6 之后，以后的应用内更新会重试并给出真实下载错误。

## v1.8.5 - 2026-08-28 - Play Game view after URP update

### 变更

- **修复项目 URP 更新后，Mac Play 下 Game 窗口随镜头转动闪物件**（Virtual Geometry 对 Game 相机用了 CPU 投影，Metal compute 视锥/HiZ 裁错）
- Play 时对 Game 相机强制走 `GetGPUProjectionMatrix` 并重裁；关掉 BigWorld 相机分块流式加载引起的远景弹出
- 新增注入 `MacVgGpuVpFixFeature.cs`（与 `MacGPUSafeGuard.cs` / `MacGPUConfig.cs` 一同 Apply）

### 使用

1. 下载 `GpuSafeGuard.app.zip` 解压到 `/Applications/`
2. Settings → **Apply Mac GPU Safe Guard**（覆盖旧补丁）
3. 重开 Unity 再 Play，转镜头确认 Game 窗口不再闪

## v1.8.4 - 2026-06-08 - Zero Performance menu, auto defaults

### 变更

- **移除全部 Unity `Performance/*` 菜单**（Mac GPU Safe Guard、SceneGuard Repair Mode / Fallback 开关 / Diagnostics / Capture、Eco Hooks、Tools 诊断项）
- **Editor 启动自动应用稳定默认**：SceneView 修复 ON、`Submit + Original Materials`、EcoHooks OFF、Diagnostics OFF
- Mac GPU Safe Guard 仅保留 `[InitializeOnLoad]` 自动 Play 保护，不再提供会写盘的 `Apply All Settings` 菜单
- SceneGuard Tools 脚本仍可通过 `Library/SceneGuard/command.txt` 触发 trace（无菜单入口）

## v1.8.3 - 2026-06-08 - SceneGuard skybox fallback sampling

### 变更

- SceneGuard **天空盒 fallback** 不再使用硬编码渐变色
- 绘制前从 `RenderSettings.skybox` → URP NepheleSky 材质 → 环境光 采样 `_SkyTint` / `_GroundColor` 等，尽量贴近 Game 天空
- Diagnostics 开启时可查看 `skybox fallback sampled source=...`

## v1.8.2 - 2026-06-08 - P4 New CL in Settings

### 新增

- Settings → **Default CL** 旁增加 **New CL…**，通过 `p4 change -i` 创建 pending changelist 并自动选为默认 CL
- 默认描述：`[Mac 适配] GpuSafeGuard`

## v1.8.1 - 2026-06-08 - Mac GPU Safe Guard apply scope trim

### 变更

- **Mac GPU Safe Guard** Apply / Re-check 不再包含 `SetURPSettings.cs`（仅保留 `MacGPUSafeGuard.cs` + `MacGPUConfig.cs`）
- 删除 bundled `Resources/templates/SetURPSettings.cs`（项目内 URP 切换脚本维持 depot 原版即可）

## v1.8.0 - 2026-06-08 - SceneGuard three-channel apply

### 新增

- **三条独立 Apply 通道**（Settings → P4 / Templates）：
  1. **Mac GPU Safe Guard** — 运行时保护（`Resources/templates/`）
  2. **SceneGuard** — SceneView 修复核心（Fallback + shaders + EcoHooks，`Resources/scene-guard/`）
  3. **SceneGuard Tools** — 诊断脚本（trace / DisableAllFeatures，`Resources/scene-guard-tools/`）
- SceneGuard 核心含：原材质重绘、gizmo 叠加、水体不透明占位
- 维护脚本：`tools/sync_scene_guard_bundles.sh`

### 文档

- `SceneGuard/unity-patches/` git 镜像与 devlog `2026-06-08-sceneview-fallback-stable.md`

## v1.7.0 - 2026-05-28 - Unity Tmp Cleanup

### 新增功能

#### 1. Unity Tmp 文件清理 (Settings 窗口)
- 新增 **Unity Tmp Cleanup** 面板，位于 Settings 窗口 Snapshot Cleanup 下方
- 扫描 `/private/tmp/Unity_*.sample.txt` 和 `unity_console_mirror.log`
- 显示文件数量和总大小
- 一键清理所有 Unity 临时采样文件
- 解决 Unity Editor 长期运行后 `/private/tmp` 堆积数十 GB 的问题

### 实现
- 新增 `UnityTmpCleaner.swift`，参照 `SnapshotManager` 模式实现
- 在 `AppState` 中添加 `unityTmpSizes` 和 `lastUnityTmpDeleteSummary` 状态
- 在 `SettingsWindow` 中添加清理 UI 面板

---

## v1.5.1 - 2026-05-20 - Watchdog 根因分类增强

### 背景
v1.5.0 前发生一次 kill（5/19 22:26），经诊断确认为 ComputeShader kernel 编译卡死主线程引发，
验证了 v1.5.0 RendererFeature 黑名单的必要性。同时发现 watchdog kill summary 缺少根因分类，
排查效率低。

### 新增功能

#### 1. 根因自动分类 (`classify_freeze_cause`)
Kill 时自动扫描 sample 堆栈 + Editor.log 尾部，输出以下分类：
- **ComputeShader kernel compilation hang** — 检测 sample 中 `ComputeShader_CUSTOM_Dispatch` / `CreateKernelVariant` 特征
- **BigWorld resource loading deadlock** — 检测 `[BigWorld]Material is null` 等资源加载错误
- **ShadowCache / Metal GPU timeout** — 检测 `The RT of per object shadow is out of range` 等
- **MagicaCloth compute pipeline hang** — 检测 MagicaCloth 相关堆栈
- **main thread deadlock** — 检测 semaphore/monitor 等待模式
- **async asset loading hang** — 检测 `AsyncGameObjectPool` 等

#### 2. Kill Summary 扩展字段
- 新增 `classification=` 行，包含上述分类结果
- 新增 `--- top blocked call chain (first 8 frames) ---` 快速堆栈摘要
- 新增 `--- recent BigWorld errors ---` 资源加载错误诊断
- 新增 `--- recent ComputeShader / Metal warnings ---` GPU 错误诊断
- 新增 `--- last 30 log lines ---` 尾部日志完整快照

#### 3. 检测模式扩展
- `recent_issue_present()` 新增 `[BigWorld]Material is null` 模式
- sample 签名提取覆盖范围扩展

### Kill 案例分析 (2026-05-19 22:26)
- **原因**: `editor log stagnant for 15s in play mode`
- **分类**: ComputeShader kernel compilation hang (Metal compiler blocking main thread)
- **根因**: ComputeShader_CUSTOM_Dispatch → CreateKernelVariant 阻塞主线程
- **影响**: 主线程完全冻结，heartbeat 消失，进程 CPU 0.3%
- **预防**: v1.5.0 RendererFeature 黑名单可禁用触发源 (SSGI/SSR/HBAO 等)

### 文件变更
- `Resources/watchdog.sh.tmpl` — 新增 `classify_freeze_cause()` 函数，扩展 `snapshot_and_kill()` 诊断输出

---

## v1.5.0 - 2026-05-19 - URP 渲染策略更新

### 背景
Unity 项目 URP 管线新增了大量重型渲染特效（TAA High、SSGI、SSR、体积云、体积光、HBAO、海洋、毛发等），
以及 CameraSystem 默认开启了 `allowHDR=true`、`allowMSAA=true`、`AntialiasingMode.TemporalAntiAliasing High`，
这些配置在 Mac Metal 平台上会导致 GPU 超时崩溃风险显著增加。

### 新增功能

#### 1. 相机抗锯齿控制 (Camera Anti-Aliasing)
- **MacGPUConfig**: 新增 `antiAliasingMode` (0=None, 1=FXAA, 2=SMAA, 3=TAA) 和 `taaQuality` (0-2)
- **MacGPUSafeGuard**: 通过反射访问 `UniversalAdditionalCameraData`，运行时设置 AA 模式 + TAA 质量
- 默认 Mac 平台关闭 TAA（约节省 15-25% GPU）

#### 2. MSAA / HDR 控制
- **MacGPUConfig**: 新增 `allowMSAA` (默认 false) 和 `allowHDR` (默认 false)
- 直接设置 `Camera.main.allowMSAA` / `allowHDR`（UnityEngine 原生属性，无需反射）
- TAA + MSAA 在 Metal 上有驱动兼容性问题

#### 3. RendererFeature 黑名单
- **MacGPUConfig**: 新增 `disabledRendererFeatures[]` 字符串数组，名称部分匹配
- **MacGPUSafeGuard**: 运行时通过反射遍历 URP asset 的 `m_RendererDataList` → `rendererFeatures`，匹配名称并设置 `isActive=false`
- Editor 菜单也同步支持 `Apply All Settings` 一键禁用
- 默认黑名单 14 项：
  - `ScreenSpaceGlobalIllumination` (SSGI, ~20-30% GPU)
  - `ScreenSpaceReflection` (SSR, ~10-15% GPU)
  - `VolumetricClouds` (体积云系统, ~15-25% GPU)
  - `Volumetric Lighting` (体积光照, ~10-15% GPU)
  - `HorizonBasedAmbientOcclusion` (HBAO, ~5-10% GPU)
  - `Fur` (毛发渲染, ~5-10% GPU)
  - `Ocean` + `FastFourierTransform` (海洋系统, ~10-15% GPU)
  - `SubsurfaceScattering` (SSS, ~3-5% GPU)
  - `角色高精度阴影` (~2-5% GPU)
  - `CloudShadow`, `ParticleCloud`, `GlobalVolumeCloud` (~3-5% GPU each)
  - `NepheleSky` (天空系统, ~3-5% GPU)

### 技术要点
- 所有新增功能遵循现有设计原则：**零 URP 命名空间依赖**，全部通过反射 + SerializedObject 实现
- 运行时反射路径覆盖 EcoEngine.URP 自定义分支和标准 URP 两种属性名约定
- Camera.main 为 null 时在 `Start()` 中自动重试
- Editor 侧使用 `SerializedObject.FindProperty()` 直接修改 asset 文件

### 文件变更
- `Resources/templates/MacGPUSafeGuard.cs` — 新增 ~500 行防护逻辑
- `Resources/templates/MacGPUConfig.cs` — 新增 49 行配置字段

---

## 2026-05-15 - kill-unity.sh 性能优化

### 问题
手动杀进程功能因为保存快照耗时导致响应很慢(5+ 秒),体验不佳。

### 优化内容

#### 1. 异步快照保存
- **慢操作后台化**: `sample` 命令和大日志 `grep` 放入后台子进程,不阻塞主流程
- **快速路径**: 基础信息(pid/heartbeat/ps)同步写入,耗时操作异步完成
- **提示改进**: 从"snapshot saved"改为"snapshot started (async)"

#### 2. 减少 sample 采样时长
- **Before**: `sample "$pid" 5` (5 秒)
- **After**: `sample "$pid" 1` (1 秒)
- 可通过 `SAMPLE_DURATION` 变量调整

#### 3. 限制日志 grep 范围
- **Before**: 全文件 grep(Unity 日志可达 GB 级)
- **After**: 只 grep 最后 10000 行(`tail -n $LOG_TAIL_LINES | grep`)
- 避免大文件全文扫描

#### 4. 新增快照跳过开关
- **环境变量**: `SKIP_SNAPSHOT=1`
- **命令行参数**: `--no-snapshot`
- **用法**: 
  ```bash
  # 极速模式,完全跳过快照
  bash kill-unity.sh --no-snapshot --all
  
  # 或使用环境变量
  SKIP_SNAPSHOT=1 bash kill-unity.sh --all
  ```

### 性能对比

| 模式 | Before | After | 提升 |
|------|--------|-------|------|
| 默认(带快照) | ~5-6 秒 | ~0.4 秒 | **12x** |
| 极速(跳过快照) | N/A | ~0.38 秒 | **15x** |

### 测试验证
- ✅ `--no-snapshot --list` 正常列出进程
- ✅ `--no-snapshot --all` 快速杀掉所有进程
- ✅ 默认模式异步保存快照,不阻塞
- ✅ 快照内容完整性保留(sample/grep 在后台完成)

### 向后兼容
- 默认行为不变(仍保存快照,只是异步化)
- 新增参数和环境变量为可选功能
- 快照目录结构和内容格式不变

### 文件变更
- `kill-unity.sh` - 主要优化
- `release/GpuSafeGuard.app/Contents/Resources/kill-unity.sh` - 同步更新
- `kill-unity.sh.bak` - 原始版本备份

---

## 历史版本

(Previous changelog entries here...)
