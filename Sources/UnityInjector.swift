import Foundation
import CryptoKit

/// Three bundled apply channels (independent P4 apply, shared default CL).
/// 现在只有一条注入通道：运行时渲染适配（Metal）。
/// 老的四条通道（SceneGuard 核心 / SceneGuard Tools / Project Patches）已删除：
/// 那些是 v1 时期为"Scene 全白/全黑"做的绕行方案（接管 SceneView 渲染）与排查脚本，
/// 现在 Scene 正常，留着只是风险面。
enum InjectorChannel: String, Sendable {
    case innerSafe = "inner-safe"

    var bundleSubdirectory: String {
        switch self {
        case .innerSafe: return "templates"
        }
    }

    var displayName: String {
        switch self {
        case .innerSafe: return "Mac Render Adapt"
        }
    }
}

struct UnityInjector {
    let channel: InjectorChannel
    let unityProjectPath: String
    let p4: P4Manager

    // 1. Runtime Play-mode rendering adaptation (Metal) + Editor MCP permanent tools
    /// 注入清单：5 个 Metal 运行时脚本（含目录 meta）+ 1 个常驻 Editor MCP 工具（TimelineExportTool），
    /// 每个脚本均附固定 GUID 的 .meta：如果交给 Unity 导入时生成，每台机器的 GUID 都不一样，
    /// 任何引用这些脚本的资产（例如 MacGPUConfig.asset）在别人机器上都会变成 Missing Script。
    static let innerSafeSpecs: [InjectorTarget] = {
        let dir = "Assets/scripts/Performance"
        let names = ["MacGPUSafeGuard", "MacGPUConfig", "MacMetalBufferGuard",
                     "MacQualityProfile", "MacVgGpuVpFixFeature"]
        var specs: [InjectorTarget] = [InjectorTarget(id: "PerformanceFolderMeta", relativePath: "Assets/scripts/Performance.meta", group: .runtime)]
        for n in names {
            specs.append(InjectorTarget(id: n, relativePath: "\(dir)/\(n).cs", group: .runtime))
            specs.append(InjectorTarget(id: n + "Meta", relativePath: "\(dir)/\(n).cs.meta", group: .runtime))
        }
        // 2. 常驻 Unity MCP 扩展工具（Assets/Editor/MCPTools.meta 已由 P4 跟踪，仅托管脚本本体与固定 GUID .meta）
        let mcpDir = "Assets/Editor/MCPTools"
        specs.append(InjectorTarget(id: "TimelineExportTool", relativePath: "\(mcpDir)/TimelineExportTool.cs", group: .editorMcp))
        specs.append(InjectorTarget(id: "TimelineExportToolMeta", relativePath: "\(mcpDir)/TimelineExportTool.cs.meta", group: .editorMcp))
        specs.append(InjectorTarget(id: "McpAiHelperTools", relativePath: "\(mcpDir)/McpAiHelperTools.cs", group: .editorMcp))
        specs.append(InjectorTarget(id: "McpAiHelperToolsMeta", relativePath: "\(mcpDir)/McpAiHelperTools.cs.meta", group: .editorMcp))
        return specs
    }()


    private var targetSpecs: [InjectorTarget] {
        Self.innerSafeSpecs
    }

    private func bundledTemplateURL(for spec: InjectorTarget) -> URL? {
        guard let base = Bundle.main.resourceURL?
            .appendingPathComponent(channel.bundleSubdirectory, isDirectory: true) else { return nil }
        return base.appendingPathComponent(spec.basename)
    }

    func check() -> [InjectorTarget] {
        guard !unityProjectPath.isEmpty else { return targetSpecs }
        let projectURL = URL(fileURLWithPath: unityProjectPath)
        return targetSpecs.map { spec in
            var t = spec
            guard let templateURL = bundledTemplateURL(for: spec) else {
                t.status = .templateMissing
                return t
            }
            let targetURL = projectURL.appendingPathComponent(spec.relativePath)
            if !FileManager.default.fileExists(atPath: targetURL.path) {
                t.status = .missing
            } else {
                let a = Self.sha256(of: templateURL)
                let b = Self.sha256(of: targetURL)
                if let a, let b, a == b {
                    t.status = .inSync
                } else {
                    t.status = .drift
                }
            }
            return t
        }
    }

    func apply(changelist: String) -> [InjectorResult] {
        guard !unityProjectPath.isEmpty else {
            return [InjectorResult(basename: "(all)", action: "ERROR: Unity project path not set", ok: false)]
        }
        let projectURL = URL(fileURLWithPath: unityProjectPath)
        var results: [InjectorResult] = []
        for t in check() {
            guard let templateURL = bundledTemplateURL(for: t) else {
                results.append(InjectorResult(basename: t.basename, action: "ERROR: bundled template not found", ok: false))
                continue
            }
            let targetURL = projectURL.appendingPathComponent(t.relativePath)
            switch t.status {
            case .inSync:
                results.append(InjectorResult(basename: t.basename, action: "一致，跳过", ok: true))
            case .templateMissing:
                results.append(InjectorResult(basename: t.basename, action: "ERROR: bundled template not found", ok: false))
            case .missing:
                // 注入文件归 App 仓库所有（真源在 GitHub），但必须在 P4 里 opened for add：
                // 不进 P4 的文件，一次干净同步/clean 就会消失。只 add 不 submit。
                do {
                    try FileManager.default.createDirectory(
                        at: targetURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    let data = try Data(contentsOf: templateURL)
                    try Self.writeFile(data, to: targetURL)

                    var opened: [String] = []
                    var failures: [String] = []
                    // 清单里已经单独列出了 .meta 和目录 meta，这里只 add 本文件本身，避免重复报告
                    for path in [targetURL.path] {
                        guard FileManager.default.fileExists(atPath: path) else { continue }
                        if p4.isTracked(file: path) { continue }
                        let r = p4.add(file: path, changelist: changelist)
                        if r.ok || Self.isAlreadyOpened(r) {
                            opened.append((path as NSString).lastPathComponent)
                        } else {
                            let snippet = (r.stderr.isEmpty ? r.stdout : r.stderr).prefix(160)
                            failures.append("\((path as NSString).lastPathComponent): \(snippet)")
                        }
                    }

                    if failures.isEmpty {
                        let detail = opened.isEmpty ? "" : " + p4 add"
                        results.append(InjectorResult(basename: t.basename, action: "已写入\(detail)", ok: true))
                    } else {
                        results.append(InjectorResult(
                            basename: t.basename,
                            action: "wrote but p4 add FAILED: \(failures.joined(separator: "; "))",
                            ok: false
                        ))
                    }
                } catch {
                    results.append(InjectorResult(basename: t.basename, action: "ERROR (write): \(error.localizedDescription)", ok: false))
                }
            case .drift:
                // 已存在的文件：能 checkout 就 checkout（只 edit，不 submit），否则直接覆盖。
                let tracked = p4.isTracked(file: targetURL.path)
                if tracked {
                    let editR = p4.checkout(file: targetURL.path, changelist: changelist)
                    if !editR.ok {
                        let snippet = (editR.stderr.isEmpty ? editR.stdout : editR.stderr).prefix(240)
                        results.append(InjectorResult(basename: t.basename, action: "p4 edit FAILED: \(snippet)", ok: false))
                        continue
                    }
                }
                do {
                    let data = try Data(contentsOf: templateURL)
                    try Self.writeFile(data, to: targetURL)
                    results.append(InjectorResult(
                        basename: t.basename,
                        action: tracked ? "p4 edit + 覆盖" : "已覆盖（文件已在 CL 中 opened for add）",
                        ok: true
                    ))
                } catch {
                    results.append(InjectorResult(basename: t.basename, action: "write FAILED: \(error.localizedDescription)", ok: false))
                }
            }
        }
        // 收尾：把"已经存在但还没进 P4"的产物补齐（尤其是 Unity 导入后生成的 .cs.meta）。
        // 少了 .meta，下次同步会让 Unity 重新生成 GUID，场景/预制体引用全断。
        do {
            var opened: [String] = []
            for t in check() {
                let targetURL = projectURL.appendingPathComponent(t.relativePath)
                for path in Self.p4PathsFor(targetURL) {
                    guard FileManager.default.fileExists(atPath: path) else { continue }
                    if p4.isTracked(file: path) { continue }
                    let r = p4.add(file: path, changelist: changelist)
                    let text = r.stdout + r.stderr
                    // "currently opened for add" = 之前就在 CL 里，不算新增
                    if r.ok && !text.contains("currently opened") {
                        opened.append((path as NSString).lastPathComponent)
                    }
                }
            }
            if !opened.isEmpty {
                let unique = Array(Set(opened)).sorted()
                results.append(InjectorResult(
                    basename: "(p4)",
                    action: "新加入 CL：" + unique.joined(separator: ", "),
                    ok: true
                ))
            }
        }

        return results
    }

    /// 外置卷 / 部分 APFS 卷上 `.atomic` 的替换步骤会失败（实测 /Volumes/UnityMac 就是），
    /// 先试原子写，失败退回普通写；只读文件先补写权限。
    static func writeFile(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path), !fm.isWritableFile(atPath: url.path) {
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
        }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            try data.write(to: url)
        }
    }

    /// 一个注入产物在 P4 里需要同时打开的文件：本体、Unity 生成的 .meta、以及所在目录的 .meta。
    /// 少加任何一个，下次干净同步都会缺东西（缺 .meta 会让 Unity 重新生成 GUID，引用全断）。
    static func p4PathsFor(_ url: URL) -> [String] {
        var paths = [url.path]
        let meta = url.path + ".meta"
        if FileManager.default.fileExists(atPath: meta) { paths.append(meta) }
        let parent = url.deletingLastPathComponent()
        // 目录的 meta 是**同级**的 <目录名>.meta，不是目录里面的文件
        let parentMeta = parent.deletingLastPathComponent()
            .appendingPathComponent(parent.lastPathComponent + ".meta").path
        if FileManager.default.fileExists(atPath: parentMeta) { paths.append(parentMeta) }
        return paths
    }

    static func isAlreadyOpened(_ r: ShellResult) -> Bool {
        let text = r.stderr + r.stdout
        return text.contains("already opened") || text.contains("already open for add")
    }

    private static func sha256(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
