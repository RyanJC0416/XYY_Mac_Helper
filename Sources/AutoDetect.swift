import Foundation

/// 新同事第一次打开时自动补全的配置。只填空字段，绝不覆盖用户已填的值。
enum AutoDetect {
    /// p4 可执行文件：优先 App 内置 p4，其次系统安装路径
    static func p4Binary() -> String? {
        if let bundled = P4Runtime.bundledBinaryPath() {
            return bundled
        }
        for p in P4Runtime.systemCandidatePaths
        where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return nil
    }

    /// 从 `p4 set` 读 P4PORT / P4CLIENT / P4USER（同事一般已经用 p4v 或命令行配过）
    static func p4Settings(binary: String) -> (port: String?, client: String?, user: String?) {
        let r = Shell.run(binary, args: ["set", "-q"])
        guard r.ok else { return (nil, nil, nil) }
        var port: String?, client: String?, user: String?
        for raw in r.stdout.split(separator: "\n") {
            let line = String(raw)
            func value(_ key: String) -> String? {
                guard line.hasPrefix(key + "=") else { return nil }
                return String(line.dropFirst(key.count + 1))
                    .components(separatedBy: " (").first?
                    .trimmingCharacters(in: .whitespaces)
            }
            if let v = value("P4PORT") { port = v }
            if let v = value("P4CLIENT") { client = v }
            if let v = value("P4USER") { user = v }
        }
        return (port, client, user)
    }

    /// 由 client root 推工程路径：<root>/client/unity（本项目的 depot 布局）
    static func unityProject(binary: String, port: String, client: String, user: String) -> String? {
        var env = ProcessInfo.processInfo.environment
        if !port.isEmpty { env["P4PORT"] = port }
        if !client.isEmpty { env["P4CLIENT"] = client }
        if !user.isEmpty { env["P4USER"] = user }
        let r = Shell.run(binary, args: ["-ztag", "info"], env: env)
        guard r.ok else { return nil }
        for raw in r.stdout.split(separator: "\n") {
            let line = String(raw)
            guard line.hasPrefix("... clientRoot ") else { continue }
            let root = String(line.dropFirst("... clientRoot ".count)).trimmingCharacters(in: .whitespaces)
            for candidate in ["\(root)/client/unity", "\(root)/unity", root]
            where FileManager.default.fileExists(atPath: candidate + "/Assets")
                && FileManager.default.fileExists(atPath: candidate + "/ProjectSettings/ProjectVersion.txt") {
                return candidate
            }
        }
        return nil
    }

    /// 按工程 ProjectVersion.txt 找匹配的 Unity；Hub 安装的优先，其次 /Applications/Unity
    static func unityEditor(forProject project: String) -> String? {
        let fm = FileManager.default
        var wanted: String?
        if let text = try? String(contentsOfFile: project + "/ProjectSettings/ProjectVersion.txt", encoding: .utf8) {
            for line in text.split(separator: "\n") where line.hasPrefix("m_EditorVersion:") {
                wanted = line.replacingOccurrences(of: "m_EditorVersion:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        var candidates: [String] = []
        if let wanted {
            candidates.append("/Applications/Unity/Hub/Editor/\(wanted)/Unity.app/Contents/MacOS/Unity")
        }
        candidates.append("/Applications/Unity/Unity.app/Contents/MacOS/Unity")
        if let hub = try? fm.contentsOfDirectory(atPath: "/Applications/Unity/Hub/Editor") {
            for v in hub.sorted().reversed() {
                candidates.append("/Applications/Unity/Hub/Editor/\(v)/Unity.app/Contents/MacOS/Unity")
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    /// 实际装的 Unity 版本（Info.plist），用来提示"版本不匹配"
    static func editorVersion(_ binary: String) -> String? {
        let plist = URL(fileURLWithPath: binary)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Info.plist")
        guard let dict = NSDictionary(contentsOf: plist) else { return nil }
        return dict["CFBundleVersion"] as? String
    }
}
