import Foundation

enum AppPaths {
    /// 新名字（XYY_Mac_Helper）；老名字的数据目录会一次性迁移过来，别让配置和快照丢。
    static let supportDirName = "XYY_Mac_Helper"
    static let legacySupportDirName = "MacGPUSafeGuard"

    static let supportDir: URL = {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appendingPathComponent(supportDirName, isDirectory: true)
        let legacy = base.appendingPathComponent(legacySupportDirName, isDirectory: true)

        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path), fm.fileExists(atPath: legacy.path) {
            // 首次以新名字启动：整目录搬过来（watchdog 脚本、快照、更新缓存都在里面）
            try? fm.moveItem(at: legacy, to: url)
        }
        // fail loud: if Application Support is unwritable, every feature breaks downstream
        try! fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static let watchdogScript = supportDir.appendingPathComponent("watchdog.sh")
    static let watchdogBaseDir = supportDir.appendingPathComponent("watchdog", isDirectory: true)
    static let watchdogLog = watchdogBaseDir.appendingPathComponent("watchdog.log")

    static let templatesDir: URL = {
        let url = supportDir.appendingPathComponent("templates", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}

enum DefaultsKey {
    /// 老 key 前缀是 gsg.*，改名时统一迁到 xyy.*（一次性，且只在目标为空时写）
    static let legacyPrefix = "gsg."
    static let prefix = "xyy."

    static func key(_ name: String) -> String { prefix + name }

    /// 在 AppState init 里调一次，把 gsg.* 的旧值搬过来
    static func migrateLegacyDefaultsIfNeeded() {
        let d = UserDefaults.standard
        // UserDefaults 是按 bundle id 分域的：改名后新域里看不到老的 gsg.*，
        // 必须显式打开老域（local.tools.gpusafeguard）读一次。
        let legacyDomains = ["local.tools.gpusafeguard"]
        let legacyStores = legacyDomains.compactMap { UserDefaults(suiteName: $0) }
        var migrated: [String] = []

        for name in ["p4Binary", "p4Port", "p4Client", "p4User", "unityProjectPath",
                     "unityEditorBinary", "defaultChangelist", "p4Password"] {
            let newKey = prefix + name
            if d.object(forKey: newKey) != nil { continue }

            // 先看同一域里的老 key（老版本用 gsg.* 存在同一个 domain 的情况）
            if let v = d.object(forKey: legacyPrefix + name) {
                d.set(v, forKey: newKey)
                migrated.append(name)
                continue
            }
            // 再看老 bundle 的域
            for store in legacyStores {
                if let v = store.object(forKey: legacyPrefix + name) {
                    d.set(v, forKey: newKey)
                    migrated.append(name)
                    break
                }
            }
        }
        if !migrated.isEmpty { d.synchronize() }
    }

    static let p4Binary = "xyy.p4Binary"
    static let p4Port = "xyy.p4Port"
    static let p4Client = "xyy.p4Client"
    static let p4User = "xyy.p4User"
    static let unityProjectPath = "xyy.unityProjectPath"
    static let unityEditorBinary = "xyy.unityEditorBinary"
    static let defaultChangelist = "xyy.defaultChangelist"
    static let p4Password = "xyy.p4Password"
}

struct WatchdogStatus: Equatable {
    var running: Bool
    var pid: Int?
    var raw: String
}

struct WatchdogConfig: Equatable {
    let project: String
    let editor: String
}

struct KillEvent: Equatable {
    let date: Date
    let reason: String
}

enum WatchdogIconState {
    case off, on, recentKill
}

struct P4Env: Equatable {
    var user: String = ""
    var client: String = ""
    var host: String = ""
    var serverAddress: String = ""
    var clientRoot: String = ""
}

struct P4ClientInfo: Identifiable, Hashable, Sendable {
    let name: String
    let root: String
    let host: String
    let stream: String
    let lineEnd: String
    let isLocalHost: Bool

    var id: String { name }

    var streamShort: String {
        let s = stream.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "经典视图" }
        return s.split(separator: "/").last.map(String.init) ?? s
    }

    var pickerLabel: String {
        let loc = isLocalHost ? "本机" : (host.isEmpty ? "跨机" : host)
        return "\(name) · \(streamShort) · [\(loc)]"
    }
}

struct P4Changelist: Identifiable, Hashable {
    let id: String
    let description: String
    let isMacAdaptation: Bool
    var label: String {
        let trimmed = description.count > 60 ? String(description.prefix(60)) + "…" : description
        return isMacAdaptation ? "\(id)  ★ \(trimmed)" : "\(id)  \(trimmed)"
    }
}

enum FileStatus: String {
    case inSync = "in sync"
    case drift = "drift"
    case missing = "missing"
    case templateMissing = "template missing"
}

enum InjectorGroup: String, Hashable {
    case runtime
    case editorMcp
}

struct InjectorTarget: Identifiable, Hashable {
    let id: String
    let relativePath: String
    var group: InjectorGroup = .runtime
    var status: FileStatus = .templateMissing

    var basename: String { (relativePath as NSString).lastPathComponent }
    var isMeta: Bool { relativePath.hasSuffix(".meta") }
}

extension Array where Element == InjectorTarget {
    /// 给 UI 用：只列脚本，meta 的状态合并到对应脚本上（任何一个不一致，脚本就显示不一致）
    var scriptsWithMetaMerged: [InjectorTarget] {
        let byPath = Dictionary(uniqueKeysWithValues: map { ($0.relativePath, $0) })
        return filter { !$0.isMeta }.map { script in
            var t = script
            if let meta = byPath[script.relativePath + ".meta"], meta.status != .inSync, t.status == .inSync {
                t.status = meta.status
            }
            return t
        }
    }
}

/// 工程自有文件的补丁条目（不是模板复制，而是往已有文件里插带标记的补丁块）。
struct PatchRow: Identifiable, Hashable {
    let id: String
    let target: String
    let note: String
    var statusText: String = "unknown"
    var ok: Bool = true
}

/// 注入文件在 P4 里的真实状态（来自 p4 fstat，不是设置里记的值）
enum P4FileState: Equatable {
    case opened(change: String, action: String)   // 已 checkout / add，在某个 CL 里（"default" 也算）
    case tracked                                  // depot 里有、但没打开
    case untracked                                // depot 里没有、也没打开 → 下次 clean 会被删
    case unknown                                  // 没查到（P4 连不上）
}

/// 注入的整体结论：内容是否一致 + 是否真的在 P4 的 CL 里
struct InjectSummary: Equatable {
    var contentOK = false
    var p4Known = false
    var openedCL: String? = nil        // 所有文件都在同一个 CL 里时的 CL 号
    var mixedCLs: [String] = []        // 分散在多个 CL
    var notInP4: [String] = []         // 没进 P4 的文件名
    var p4Error: String? = nil
    var patchesPending = 0            // 还没打的工程文件补丁数
    var patchProblems: [String] = []   // 补丁锚点找不到等

    var p4OK: Bool { p4Known && notInP4.isEmpty && mixedCLs.isEmpty && openedCL != nil }
    var allOK: Bool { contentOK && p4OK && patchesPending == 0 && patchProblems.isEmpty }
}

struct FilePatchRow: Identifiable, Equatable {
    var id: String { patch.id }
    let patch: FilePatch
    let status: FilePatchStatus
}

struct InjectorResult: Identifiable, Hashable {
    let id = UUID()
    let basename: String
    let action: String
    let ok: Bool
}
