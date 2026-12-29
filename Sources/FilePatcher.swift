import Foundation

/// 工程自有文件的**局部补丁**。
///
/// 为什么不整份覆盖：这些是项目自己的代码（例如 Assets/Editor/Perforce/CmdUtils.cs），
/// 整份覆盖会在别人改进它之后把改动冲掉。这里只按「锚点 → 替换」改几段，
/// 锚点找不到就报冲突、绝不硬写，可重复执行（已经是目标内容就跳过）。
///
/// 规则存在 App 包里的 Resources/patches/*.json，由 build.sh 拷进去。
struct FilePatchRule: Decodable, Equatable {
    let find: String
    let replace: String
}

struct FilePatch: Decodable, Identifiable, Equatable {
    let id: String
    let relativePath: String
    let rules: [FilePatchRule]
    var packName: String = ""

    enum CodingKeys: String, CodingKey {
        case id, relativePath, rules
    }

    /// 兜底文案：规则没写说明时用文件名
    var basename: String { (relativePath as NSString).lastPathComponent }
}

struct PatchPackMeta: Equatable {
    let packName: String
    let title: String
    let subtitle: String
    let icon: String
}

enum AdaptationCatalog {
    static let runtimeScriptsKey = "__runtime_scripts__"
    static let editorMcpToolsKey = "__editor_mcp_tools__"

    static let packOrder: [String] = [
        "volumetric_clouds_metal",
        "ssgi_ssr_metal_nan_guard",
        "graphics_settings_macos",
        "input_macos",
        "osx_standalone_build",
        "bintools_macos",
        "p4_tool_macos",
        "wwise_macos",
        "unity_mcp_macos",
    ]

    static func packMeta(for packName: String) -> PatchPackMeta {
        switch packName {
        case "volumetric_clouds_metal":
            return PatchPackMeta(
                packName: packName,
                title: "体积云 Metal 着色器",
                subtitle: "HLSL / Compute 越界与 NaN 保护",
                icon: "cloud.fill"
            )
        case "ssgi_ssr_metal_nan_guard":
            return PatchPackMeta(
                packName: packName,
                title: "SSGI / SSR Metal 防雪花",
                subtitle: "SSR/SSGI/降噪 Compute 的 NaN/+Inf 与边界清洗",
                icon: "sparkles"
            )
        case "graphics_settings_macos":
            return PatchPackMeta(
                packName: packName,
                title: "画质调试面板 (F2)",
                subtitle: "macOS F2 入口、设备信息防崩与 NVIDIA 项置灰回退",
                icon: "slider.horizontal.3"
            )
        case "input_macos":
            return PatchPackMeta(
                packName: packName,
                title: "输入系统 macOS 兼容",
                subtitle: "屏蔽 macOS CapsLock 亮灯锁存态导致的吞键、自爆/血遁误触与切窗输入卡死",
                icon: "keyboard.fill"
            )
        case "osx_standalone_build":
            return PatchPackMeta(
                packName: packName,
                title: "Mac 原生出包与运行兼容",
                subtitle: "OSXPlayer 登录握手、URP 序列化防崩、视频解码 Shader 与 xasset 目录修复",
                icon: "shippingbox.fill"
            )
        case "bintools_macos":
            return PatchPackMeta(
                packName: packName,
                title: "BinTools 导表工具",
                subtitle: "osx-arm64 原生编译与 Watch 增量构建修复",
                icon: "tablecells"
            )
        case "p4_tool_macos":
            return PatchPackMeta(
                packName: packName,
                title: "编辑器与 P4 工具链",
                subtitle: "macOS 命令执行、P4 CLI、Timeline/编辑器窗口与视频兼容",
                icon: "terminal"
            )
        case "wwise_macos":
            return PatchPackMeta(
                packName: packName,
                title: "Wwise 音频系统",
                subtitle: "Mac SoundBank 路径回退与平台分支兼容",
                icon: "speaker.wave.2.fill"
            )
        case "unity_mcp_macos":
            return PatchPackMeta(
                packName: packName,
                title: "Unity MCP 集成与 AI 友好增强",
                subtitle: "macOS AI 增强版 Server、Nullable/Enum Schema、退 Play 防崩护栏与 BT 落盘强校验",
                icon: "puzzlepiece.extension.fill"
            )
        default:
            return PatchPackMeta(
                packName: packName,
                title: packName.isEmpty ? "其他工程补丁" : packName,
                subtitle: "跨平台局部锚点补丁",
                icon: "wrench.and.screwdriver"
            )
        }
    }

    static func sortPackNames(_ names: [String]) -> [String] {
        names.sorted { a, b in
            let ia = packOrder.firstIndex(of: a) ?? Int.max
            let ib = packOrder.firstIndex(of: b) ?? Int.max
            if ia != ib { return ia < ib }
            return a < b
        }
    }

    static func description(for patch: FilePatch) -> String {
        switch patch.id {
        case "bintools-public-helper-osx": return "macOS 路径与跨平台进程辅助"
        case "bintools-start-bat-osx": return "屏蔽 Windows .bat 脚本调用"
        case "bintools-cmd-csproj-osx": return "osx-arm64 命令行构建目标"
        case "bintools-core-csproj-osx": return "核心库跨平台编译配置"
        case "bintools-cmd-program-watch": return "Watch 模式全量复检与幽灵报错清理"
        case "cmdutils": return "macOS Shell 命令与终端适配"
        case "perforceutils": return "Perforce CLI 跨平台调用适配"
        case "dataunion-multivalue": return "Summer.Collections 跨平台兼容"
        case "cutscene-video-macos": return "Cutscene 视频对比 macOS 兼容"
        case "timeline-addtrack-menu-macos": return "Timeline 加号建轨菜单 macOS 屏幕边界兼容（防 Not implemented on OSX）"
        case "ainpc-debugger-window-macos": return "AINpc 调试浮窗 macOS 屏幕边界兼容（防 Not implemented on OSX）"
        case "wins-screen-manager-macos": return "世界编辑器 ScreenManager macOS DPI/屏幕布局兼容（隔离 Win32 API）"
        case "wins-search-menu-window-macos": return "SearchMenuWindow 弹窗防空窗残留与异常安全关闭（macOS）"
        case "unity-mcp-lifecycle-macos": return "macOS 优先拉起 Helper AI 增强版 McpServer + 自动查 dotnet/RollForward + 默认自连"
        case "unity-mcp-schema-macos": return "解包 Nullable<T>/long/Enum 参数 Schema（修 expected_revision 等弱类型误判）"
        case "unity-mcp-refresh-guard-macos": return "macOS 退 Play Mode 10s 域重载防崩护栏 + 合法参数枚举报错提示"
        case "unity-mcp-bt-saver-clean": return "BT 写盘强清 (Clone) 污染并兜底 SaveAssets"
        case "unity-mcp-bt-commit-verify": return "bt_commit_edit 落盘前后字节校验与重试（杜绝假成功未写盘）"
        case "osx-conn-login-type": return "补齐 OSXPlayer 登录握手平台映射（防服务端踢断）"
        case "osx-svo-pathfinder-skip": return "macOS 跳过 Windows 独占 EcoSVO 寻路插件加载"
        case "osx-xasset-longpath": return "限制 \\\\?\\ 长路径前缀仅在 Windows 生效"
        case "osx-xasset-platform-abi": return "补齐 StandaloneOSX 的 ARM64/x64 架构 ABI 解析"
        case "osx-xasset-builder-dirs": return "xasset 构包写文件前自动创建缺失目录"
        case "osx-xasset-buildversions-dirs": return "xasset BuildVersions 写缓存/归档前自动建目录"
        case "osx-shader-variant-collector-dirs": return "ShaderVariantCollector 写日志前自动建 BuildLogs 目录"
        case "osx-build-option-construct": return "新增 E_PERFORM_TYPE.osx 与增量 cleanBuildCache 参数"
        case "osx-check-only-builder": return "CheckOnly 门禁支持 StandaloneOSX 编译目标"
        case "osx-manual-builder": return "ManualBuilder 支持 OSX、符号链接 P4 CL 查询与只读覆盖"
        case "osx-perform-build-window": return "出包窗口识别 StandaloneOSX 平台与输出目录"
        case "osx-perform-builder": return "OSX 出包全链（ARM64/增量/HybridCLR/隐私描述/URP 防崩/VideoDecode Shader）"
        case "worldvdb-precompute-bounds-guard": return "WorldVDB 预计算越界保护"
        case "worldvdb-core-bounds-guard": return "WorldVDB 采样越界保护"
        case "objectvdb-sky-lockfree-store": return "ObjectVDB 无锁写入修复"
        case "worldvdb-density-premask-bounds-guard": return "密度预遮罩越界保护"
        case "volumetric-clouds-raymarch-loop-guard": return "光线步进循环守卫"
        case "volumetric-clouds-reprojection-nan-guard": return "重投影 NaN 清洗"
        case "volumetric-clouds-reproject-sanitize": return "重投影 Compute 清洗"
        case "wwise-mac-basepath-windows": return "SoundBank 路径回退 Windows 资源"
        case "wwise-mac-build-preprocessor": return "Mac 构建预处理适配"
        case "wwise-proxy-mac-platform": return "Wwise 平台分支兼容"
        case "graphics-debugger-macos": return "macOS 运行时 F2 画质面板入口与管线延迟初始化兜底"
        case "graphics-gui-view-macos": return "设备信息/跑分 macOS 安全兜底（防 NotSupportedException）"
        case "graphics-player-gui-macos": return "NVIDIA DLSS/NR/Reflex/帧生成在 macOS 置灰禁用与自动回退"
        case "ssr-metal-nan-guard": return "SSR 粗糙度除零、零向量归一化、边缘下溢与历史帧 NaN 清洗"
        case "ssgi-metal-nan-guard": return "SSGI +Inf/NaN 全链路拦截（防 RgbToHsv 溢出闪白球）"
        case "diffuse-denoiser-metal-nan-guard": return "SSGI 降噪 sigma 防除零、远景过滤与 R11G11B10f 清洗"
        case "input-action-base-macos-capslock": return "macOS 屏蔽 CapsLock 亮灯锁存态修饰判定与误触（防 1/2/3 法宝与左键被吞及误触自爆/血遁）"
        case "input-system-manager-macos-capslock-resume": return "macOS 切回窗口恢复输入时忽略 CapsLock 亮灯态（防永久卡在等待按键释放）"
        default: return shortenPath(patch.relativePath, keep: 3)
        }
    }

    static func shortenPath(_ path: String, keep: Int = 3) -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count > keep else { return path }
        return "…/" + parts.suffix(keep).joined(separator: "/")
    }
}

enum FilePatchStatus: Equatable {
    case applied          // 全部规则已是目标内容
    case pending          // 全部规则都还能匹配到锚点 → 需要打
    case partial          // 一部分已打、一部分还能打
    case conflict(String) // 锚点找不到（工程已改动）或文件不存在

    var isPending: Bool {
        switch self {
        case .pending, .partial: return true
        case .applied, .conflict: return false
        }
    }
}

enum FilePatcher {
    static let folderName = "patches"

    /// 从 App 包里读全部补丁定义。读不到返回空（不影响其它功能）。
    static func loadAll(from dirURL: URL? = Bundle.main.resourceURL?.appendingPathComponent(folderName)) -> [FilePatch] {
        guard let dir = dirURL else { return [] }
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        var patches: [FilePatch] = []
        let sortedFiles = files
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in sortedFiles {
            guard let data = try? Data(contentsOf: url) else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            if var list = try? JSONDecoder().decode([FilePatch].self, from: data) {
                for i in list.indices {
                    list[i].packName = stem
                }
                patches.append(contentsOf: list)
            }
        }
        return patches
    }

    static func status(of patch: FilePatch, projectPath: String) -> FilePatchStatus {
        guard !projectPath.isEmpty else { return .conflict("未设置工程路径") }
        let url = URL(fileURLWithPath: projectPath).appendingPathComponent(patch.relativePath).standardizedFileURL
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return .conflict("文件不存在或无法读取")
        }

        var applied = 0
        var pending = 0
        for rule in patch.rules {
            if text.contains(rule.replace) { applied += 1 }
            else if text.contains(rule.find) { pending += 1 }
            else { return .conflict("锚点未找到（这段代码已被改动）") }
        }
        if pending == 0 { return .applied }
        if applied == 0 { return .pending }
        return .partial
    }

    /// 打补丁。已跟踪的文件先 `p4 edit`，保证一次干净同步后补丁仍在 CL 里。
    static func apply(_ patch: FilePatch, projectPath: String, p4: P4Manager, changelist: String) -> InjectorResult {
        let url = URL(fileURLWithPath: projectPath).appendingPathComponent(patch.relativePath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return InjectorResult(basename: patch.basename, action: "补丁跳过：文件不存在", ok: false)
        }
        guard var text = try? String(contentsOf: url, encoding: .utf8) else {
            return InjectorResult(basename: patch.basename, action: "补丁跳过：无法读取（编码问题）", ok: false)
        }

        var changed = 0
        var refreshed = 0
        for rule in patch.rules {
            if text.contains(rule.replace) { refreshed += 1; continue }
            guard text.contains(rule.find) else {
                return InjectorResult(basename: patch.basename,
                                      action: "补丁冲突：锚点未找到，已跳过（工程代码可能被改过）", ok: false)
            }
            text = text.replacingOccurrences(of: rule.find, with: rule.replace)
            changed += 1
        }

        if changed == 0 {
            return InjectorResult(basename: patch.basename,
                                  action: "补丁已在位（\(refreshed) 段规则均已生效）", ok: true)
        }

        // 已跟踪 → 先 checkout，再写
        if p4.isTracked(file: url.path) {
            let r = p4.edit(file: url.path, changelist: changelist)
            if !r.ok && !UnityInjector.isAlreadyOpened(r) {
                let msg = (r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                return InjectorResult(basename: patch.basename, action: "补丁失败：p4 edit 未成功（\(msg.prefix(80))）", ok: false)
            }
        }

        do {
            try UnityInjector.writeFile(Data(text.utf8), to: url)
        } catch {
            return InjectorResult(basename: patch.basename, action: "补丁写入失败：\(error.localizedDescription)", ok: false)
        }

        // 写完自检：每段替换的目标内容都得在
        let after = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let missing = patch.rules.filter { !after.contains($0.replace) }.count
        if missing > 0 {
            return InjectorResult(basename: patch.basename, action: "补丁写入后仍有 \(missing) 段未生效", ok: false)
        }
        return InjectorResult(basename: patch.basename, action: "已打补丁（\(changed) 段，已放入 CL \(changelist.isEmpty ? "default" : changelist)）", ok: true)
    }
}
