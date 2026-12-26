import Foundation

/// 统一管理 Helper 自带 `p4` 二进制、凭据环境与独立 `P4TICKETS` 隔离，
/// 让全应用（P4Manager / 提交工具 / 导表 / 本地构建 / PSP）脱离外部 `p4` CLI 与外部登录态。
enum P4Runtime {
    static let systemCandidatePaths = [
        "/usr/local/bin/p4",
        "/opt/homebrew/bin/p4",
        "/usr/bin/p4",
    ]

    private static let authErrorMarkers = [
        "your session has expired",
        "please login again",
        "perforce password (p4passwd) invalid or unset",
        "password not allowed at this server security level",
        "password invalid",
        "must login",
    ]

    /// App 包内（或源码开发态）自带的 arm64 `p4` 路径
    static func bundledBinaryPath() -> String? {
        let fm = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/p4").path,
           fm.isExecutableFile(atPath: bundled) {
            return bundled
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/Resources/bin/p4"
        if fm.isExecutableFile(atPath: devFallback) {
            return devFallback
        }
        let appSupport = AppPaths.supportDir.appendingPathComponent("bin/p4").path
        if fm.isExecutableFile(atPath: appSupport) {
            return appSupport
        }
        return nil
    }

    /// 解析实际使用的 `p4` 可执行文件路径：
    /// 1. 用户显式填写的自定义路径（非系统默认探测路径）
    /// 2. App 内置 `bin/p4`（默认，免外部安装）
    /// 3. 用户填写的系统路径或常见系统路径兜底
    static func resolveBinary(configured: String = "") -> String {
        let fm = FileManager.default
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty,
           !systemCandidatePaths.contains(trimmed),
           fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        if let bundled = bundledBinaryPath() {
            return bundled
        }
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        for p in systemCandidatePaths where fm.isExecutableFile(atPath: p) {
            return p
        }
        return trimmed.isEmpty ? "/usr/local/bin/p4" : trimmed
    }

    static func isUsingBundled(configured: String = "") -> Bool {
        guard let bundled = bundledBinaryPath() else { return false }
        return resolveBinary(configured: configured) == bundled
    }

    /// Helper 私有 ticket 文件路径（避免与外部 ~/.p4tickets 互相污染或被其过期记录阻塞）
    static var isolatedTicketsPath: String {
        AppPaths.supportDir.appendingPathComponent("p4tickets").path
    }

    static func globalArgs(port: String, client: String, user: String) -> [String] {
        var args = ["-C", "utf8"]
        if !port.isEmpty { args += ["-p", port] }
        if !user.isEmpty { args += ["-u", user] }
        if !client.isEmpty { args += ["-c", client] }
        return args
    }

    static func isAuthError(_ text: String) -> Bool {
        let low = text.lowercased()
        return authErrorMarkers.contains { low.contains($0) }
    }

    // MARK: - Perforce Wildcard Path Codec (%, @, #, *)

    private static let revSuffixRegex = try! NSRegularExpression(pattern: "#(?:\\d+|none|head)$", options: [.caseInsensitive])
    private static let unescapeRegex = try! NSRegularExpression(pattern: "%(25|40|23|2[aA])", options: [])
    private static let depotSafeRegex = try! NSRegularExpression(pattern: "%(?:25|40|23|2[aA])|([%@#\\*])", options: [])

    static func stripP4Rev(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = trimmed as NSString
        let range = NSRange(location: 0, length: ns.length)
        return revSuffixRegex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
    }

    /// Escape a LITERAL (unescaped) local filesystem path into Perforce wildcard syntax once.
    static func escapeP4Path(_ rawPath: String) -> String {
        rawPath
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "@", with: "%40")
            .replacingOccurrences(of: "#", with: "%23")
            .replacingOccurrences(of: "*", with: "%2A")
    }

    /// Single-pass lossless unescape from Perforce depot syntax (%40/%23/%2A/%25) to literal path.
    static func unescapeP4Path(_ p4Path: String) -> String {
        guard p4Path.contains("%") else { return p4Path }
        let ns = p4Path as NSString
        let matches = unescapeRegex.matches(in: p4Path, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return p4Path }
        var out = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            let code = ns.substring(with: m.range(at: 1)).lowercased()
            switch code {
            case "25": out += "%"
            case "40": out += "@"
            case "23": out += "#"
            case "2a": out += "*"
            default: out += ns.substring(with: m.range)
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    /// Convert a depot (`//...`) or literal local path into a safe single-escaped P4 file argument
    /// without double-escaping existing %40/%23/%2A/%25 tokens in depot paths.
    static func toP4FileArg(_ path: String) -> String {
        let cleaned = stripP4Rev(path)
        guard !cleaned.isEmpty else { return "" }
        if !cleaned.hasPrefix("//") {
            return escapeP4Path(cleaned)
        }
        let ns = cleaned as NSString
        let matches = depotSafeRegex.matches(in: cleaned, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return cleaned }
        var out = ""
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            }
            let rawRange = m.range(at: 1)
            if rawRange.location != NSNotFound {
                let ch = ns.substring(with: rawRange)
                switch ch {
                case "%": out += "%25"
                case "@": out += "%40"
                case "#": out += "%23"
                case "*": out += "%2A"
                default: out += ch
                }
            } else {
                out += ns.substring(with: m.range)
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            out += ns.substring(from: cursor)
        }
        return out
    }

    static func userFromTickets(for p4Port: String, ticketsPath: String? = nil) -> String {
        guard !p4Port.isEmpty else { return "" }
        let path = ticketsPath ?? (NSHomeDirectory() + "/.p4tickets")
        guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        let normalizedPort = p4Port.hasPrefix("ssl:") ? String(p4Port.dropFirst(4)) : p4Port
        for line in content.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let server = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let userTicket = String(parts[1]).trimmingCharacters(in: .whitespaces)
            let userParts = userTicket.split(separator: ":", maxSplits: 1)
            guard userParts.count == 2 else { continue }
            let user = String(userParts[0])
            if server == normalizedPort || server == p4Port {
                return user
            }
        }
        return ""
    }

    /// 构造供 Swift `Shell` 与所有 Python 子进程共用的完整 P4 环境变量。
    /// 线程安全：未显式传入的字段自动从 `UserDefaults.standard` 读取当前已保存的 Helper 配置。
    static func processEnvironment(
        binary: String? = nil,
        port: String? = nil,
        client: String? = nil,
        user: String? = nil,
        password: String? = nil
    ) -> [String: String] {
        let d = UserDefaults.standard
        func pick(_ override: String?, key: String) -> String {
            if let override, !override.isEmpty { return override }
            return d.string(forKey: key) ?? ""
        }
        let cfgBinary = binary ?? (d.string(forKey: DefaultsKey.p4Binary) ?? "")
        let cfgPort = pick(port, key: DefaultsKey.p4Port).trimmingCharacters(in: .whitespacesAndNewlines)
        let cfgClient = pick(client, key: DefaultsKey.p4Client).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawUser = pick(user, key: DefaultsKey.p4User).trimmingCharacters(in: .whitespacesAndNewlines)
        let cfgPassword = password ?? (d.string(forKey: DefaultsKey.p4Password) ?? "")

        let resolvedBin = resolveBinary(configured: cfgBinary)
        var e = ProcessInfo.processInfo.environment
        if e["HOME"] == nil || e["HOME"]!.isEmpty { e["HOME"] = NSHomeDirectory() }
        if e["USER"] == nil || e["USER"]!.isEmpty { e["USER"] = NSUserName() }
        if e["LOGNAME"] == nil || e["LOGNAME"]!.isEmpty { e["LOGNAME"] = NSUserName() }
        if e["LANG"] == nil || e["LANG"]!.isEmpty { e["LANG"] = "en_US.UTF-8" }
        if e["LC_ALL"] == nil || e["LC_ALL"]!.isEmpty { e["LC_ALL"] = "en_US.UTF-8" }
        if e["P4CHARSET"] == nil || e["P4CHARSET"]!.isEmpty { e["P4CHARSET"] = "utf8" }

        var pathParts: [String] = []
        let binDir = (resolvedBin as NSString).deletingLastPathComponent
        if !binDir.isEmpty { pathParts.append(binDir) }
        for extra in [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
            if !pathParts.contains(extra) { pathParts.append(extra) }
        }
        if let existing = e["PATH"], !existing.isEmpty {
            for p in existing.split(separator: ":").map(String.init) where !p.isEmpty && !pathParts.contains(p) {
                pathParts.append(p)
            }
        }
        e["PATH"] = pathParts.joined(separator: ":")
        e["XYY_P4_BINARY"] = resolvedBin
        e["XYY_HELPER_INTERNAL"] = "1"

        if !cfgPort.isEmpty { e["P4PORT"] = cfgPort }
        if !cfgClient.isEmpty { e["P4CLIENT"] = cfgClient }
        let resolvedUser = rawUser.isEmpty ? userFromTickets(for: cfgPort) : rawUser
        if !resolvedUser.isEmpty { e["P4USER"] = resolvedUser }
        if !cfgPassword.isEmpty {
            e["P4PASSWD"] = cfgPassword
            e["P4TICKETS"] = isolatedTicketsPath
        }
        return e
    }

    static func localHostCandidates(extraHost: String = "") -> Set<String> {
        var cands = Set<String>()
        var raw = [ProcessInfo.processInfo.hostName]
        if let localized = Host.current().localizedName, !localized.isEmpty {
            raw.append(localized)
        }
        if !extraHost.isEmpty { raw.append(extraHost) }
        for item in raw {
            let low = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !low.isEmpty else { continue }
            cands.insert(low)
            if low.hasSuffix(".local") {
                cands.insert(String(low.dropLast(6)))
            } else {
                cands.insert(low + ".local")
            }
            if let dot = low.firstIndex(of: ".") {
                cands.insert(String(low[..<dot]))
            }
        }
        return cands
    }

    static func isLocalClientHost(_ host: String, localHosts: Set<String>, root: String = "") -> Bool {
        let low = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !low.isEmpty {
            if localHosts.contains(low) { return true }
            if low.hasSuffix(".local"), localHosts.contains(String(low.dropLast(6))) { return true }
            if let dot = low.firstIndex(of: "."), localHosts.contains(String(low[..<dot])) { return true }
            return false
        }
        return root.hasPrefix("/")
    }

    /// 当服务端要求 ticket（如 security>=3）时，使用已配置密码写入 Helper 私有 P4TICKETS 并重试。
    static func tryAutoLogin(
        binary: String,
        port: String,
        user: String,
        password: String,
        cwd: String?,
        env: [String: String]
    ) -> Bool {
        guard !password.isEmpty else { return false }
        var loginEnv = env
        loginEnv.removeValue(forKey: "P4PASSWD")
        loginEnv["P4TICKETS"] = isolatedTicketsPath
        var args = ["-C", "utf8"]
        if !port.isEmpty { args += ["-p", port] }
        if !user.isEmpty { args += ["-u", user] }
        args.append("login")
        let r = Shell.run(binary, args: args, cwd: cwd, env: loginEnv, stdin: password + "\n")
        if FileManager.default.fileExists(atPath: isolatedTicketsPath) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: isolatedTicketsPath)
        }
        return r.ok
    }
}

struct P4Manager {
    let p4Binary: String
    let p4Port: String
    let p4Client: String
    let p4User: String
    let p4Password: String
    let cwd: String?

    private var resolvedBinary: String {
        P4Runtime.resolveBinary(configured: p4Binary)
    }

    private var effectiveUser: String {
        let u = p4User.trimmingCharacters(in: .whitespacesAndNewlines)
        return u.isEmpty ? P4Runtime.userFromTickets(for: p4Port) : u
    }

    private var p4Env: [String: String] {
        P4Runtime.processEnvironment(
            binary: p4Binary,
            port: p4Port,
            client: p4Client,
            user: p4User,
            password: p4Password
        )
    }

    private func runP4(_ args: [String], stdin: String? = nil) -> ShellResult {
        let bin = resolvedBinary
        let env = p4Env
        let fullArgs = P4Runtime.globalArgs(port: p4Port, client: p4Client, user: effectiveUser) + args
        let first = Shell.run(bin, args: fullArgs, cwd: cwd, env: env, stdin: stdin)
        if (!first.ok || first.stdout.isEmpty),
           !p4Password.isEmpty,
           P4Runtime.isAuthError(first.stderr + "\n" + first.stdout) {
            if P4Runtime.tryAutoLogin(binary: bin, port: p4Port, user: effectiveUser, password: p4Password, cwd: cwd, env: env) {
                return Shell.run(bin, args: fullArgs, cwd: cwd, env: env, stdin: stdin)
            }
        }
        return first
    }

    func readEnv() -> (P4Env, String?) {
        var env = P4Env()
        let infoR = runP4(["info"])
        guard infoR.ok else {
            return (env, "p4 info: \(infoR.stderr.isEmpty ? infoR.stdout : infoR.stderr)")
        }
        let setR = runP4(["set"])
        for raw in setR.stdout.split(separator: "\n") {
            let s = String(raw)
            if s.hasPrefix("P4USER=") { env.user = parseSetValue(s) }
            else if s.hasPrefix("P4CLIENT=") { env.client = parseSetValue(s) }
            else if s.hasPrefix("P4HOST=") { env.host = parseSetValue(s) }
        }
        for raw in infoR.stdout.split(separator: "\n") {
            let s = String(raw)
            if let v = strip(prefix: "User name: ", from: s) { env.user = v }
            else if let v = strip(prefix: "Client name: ", from: s) { env.client = v }
            else if let v = strip(prefix: "Client host: ", from: s) { env.host = v }
            else if let v = strip(prefix: "Server address: ", from: s) { env.serverAddress = v }
            else if let v = strip(prefix: "Client root: ", from: s) { env.clientRoot = v }
        }
        return (env, nil)
    }

    /// 单次 `p4 -ztag clients -u <user>` 获取名下所有 Workspace（含 Root / Host / Stream / LineEnd，实测 ~37ms）。
    func listClients(user: String? = nil, currentHost: String = "") -> ([P4ClientInfo], String?) {
        var targetUser = (user?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? effectiveUser
        var resolvedHost = currentHost
        if targetUser.isEmpty {
            let (env, err) = readEnv()
            if let err { return ([], err) }
            targetUser = env.user.trimmingCharacters(in: .whitespacesAndNewlines)
            if resolvedHost.isEmpty { resolvedHost = env.host }
        }
        guard !targetUser.isEmpty else { return ([], nil) }
        let r = runP4(["-vnet.maxwait=8", "-ztag", "clients", "-u", targetUser])
        if !r.ok {
            let msg = r.stderr.isEmpty ? r.stdout : r.stderr
            return ([], msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        let localHosts = P4Runtime.localHostCandidates(extraHost: resolvedHost)
        var items: [P4ClientInfo] = []
        var cur: [String: String] = [:]

        func flush() {
            guard let name = cur["client"], !name.isEmpty else { cur = [:]; return }
            let root = cur["Root"] ?? ""
            let host = cur["Host"] ?? ""
            let stream = cur["Stream"] ?? ""
            let lineEnd = cur["LineEnd"] ?? ""
            let isLocal = P4Runtime.isLocalClientHost(host, localHosts: localHosts, root: root)
            items.append(P4ClientInfo(
                name: name,
                root: root,
                host: host,
                stream: stream,
                lineEnd: lineEnd,
                isLocalHost: isLocal
            ))
            cur = [:]
        }

        for raw in r.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.isEmpty { flush(); continue }
            guard line.hasPrefix("... ") else { continue }
            let body = line.dropFirst(4)
            guard let sp = body.firstIndex(of: " ") else { continue }
            let key = String(body[..<sp])
            let val = String(body[body.index(after: sp)...])
            if key == "client", cur["client"] != nil { flush() }
            cur[key] = val
        }
        flush()

        let currentClientLow = p4Client.lowercased()
        items.sort { a, b in
            if a.isLocalHost != b.isLocalHost { return a.isLocalHost && !b.isLocalHost }
            let aCur = a.name.lowercased() == currentClientLow
            let bCur = b.name.lowercased() == currentClientLow
            if aCur != bCur { return aCur && !bCur }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        return (items, nil)
    }

    func listPendingChangelists(env: P4Env) -> ([P4Changelist], String?) {
        var args = ["changes", "-s", "pending", "-l"]
        if !env.user.isEmpty { args += ["-u", env.user] }
        if !env.client.isEmpty { args += ["-c", env.client] }
        let r = runP4(args)
        if !r.ok {
            return ([], r.stderr.isEmpty ? r.stdout : r.stderr)
        }

        var result: [P4Changelist] = []
        var currentId: String? = nil
        var currentDesc: [String] = []

        func commit() {
            guard let id = currentId else { return }
            let desc = currentDesc.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isMac = desc.contains("Mac 适配") || desc.contains("[Mac")
            result.append(P4Changelist(id: id, description: desc, isMacAdaptation: isMac))
            currentId = nil
            currentDesc = []
        }

        for raw in r.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            let s = String(raw)
            if s.hasPrefix("Change ") {
                commit()
                let parts = s.split(separator: " ")
                if parts.count > 1 { currentId = String(parts[1]) }
            } else {
                let trimmed = s.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty, currentId != nil {
                    currentDesc.append(trimmed)
                }
            }
        }
        commit()
        return (result, nil)
    }

    /// Creates a pending changelist via `p4 change -i`. Returns new change number.
    func createChangelist(description: String) -> (String?, String?) {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (nil, "changelist description is empty")
        }
        let descBody = trimmed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "\t\($0)" }
            .joined(separator: "\n")
        let spec = "Change:\tnew\nDescription:\n\(descBody)\n\n"
        let r = runP4(["change", "-i"], stdin: spec)
        guard r.ok else {
            let msg = r.stderr.isEmpty ? r.stdout : r.stderr
            return (nil, msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let combined = r.stdout + r.stderr
        guard let id = Self.parseCreatedChangeId(from: combined) else {
            return (nil, "p4 change succeeded but could not parse change number")
        }
        return (id, nil)
    }

    /// Perforce treats %, @, #, * as revision/wildcard specifiers in file args.
    /// Delegates to `P4Runtime.toP4FileArg` so local paths get escaped once and depot paths are never double-escaped.
    private static func escapeP4Path(_ path: String) -> String {
        P4Runtime.toP4FileArg(path)
    }

    func edit(file: String, changelist: String) -> ShellResult {
        var args = ["edit"]
        if !changelist.isEmpty { args += ["-c", changelist] }
        args.append(Self.escapeP4Path(file))
        return runP4(args)
    }

    /// 只做 checkout 语义的封装：`p4 edit` 成功即已 checkout。
    /// 本 App 不允许 submit / add —— 注入文件归 App 自己的仓库所有。
    func checkout(file: String, changelist: String) -> ShellResult {
        edit(file: file, changelist: changelist)
    }

    /// 批量查询文件的 P4 状态。`-vnet.maxwait=8`：这台服务器偶尔不响应，别让 UI 一直转。
    /// 返回 nil 表示 P4 查询本身失败（连不上 / 认证失败），此时不能下任何结论。
    func fileStates(_ paths: [String]) -> ([String: P4FileState]?, String?) {
        guard !paths.isEmpty else { return ([:], nil) }
        let escapedPaths = paths.map(Self.escapeP4Path)
        let r = runP4(["-vnet.maxwait=8", "-ztag", "fstat"] + escapedPaths)
        var result: [String: P4FileState] = [:]
        for p in paths { result[p] = .untracked }

        var current: [String: String] = [:]
        func flush() {
            guard let file = current["clientFile"] else { current = [:]; return }
            if let action = current["action"] {
                result[file] = .opened(change: current["change"] ?? "default", action: action)
            } else if current["headRev"] != nil, current["headAction"] != "delete" {
                result[file] = .tracked
            } else {
                result[file] = .untracked
            }
            current = [:]
        }
        for raw in r.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.isEmpty { flush(); continue }
            guard line.hasPrefix("... ") else { continue }
            let body = line.dropFirst(4)
            guard let sp = body.firstIndex(of: " ") else { continue }
            let key = String(body[..<sp]), value = String(body[body.index(after: sp)...])
            if key == "depotFile", current["clientFile"] != nil { flush() }
            current[key] = value
        }
        flush()

        // 连接/认证类失败：stdout 为空且 stderr 里不是单纯的 "no such file"
        let err = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let onlyMissing = err.split(separator: "\n").allSatisfy { $0.contains("no such file") || $0.contains("not in client view") }
        if r.stdout.isEmpty && !err.isEmpty && !onlyMissing {
            return (nil, err.split(separator: "\n").first.map(String.init) ?? err)
        }
        return (result, nil)
    }

    /// 某个 CL 是否还是本 client 的 pending CL（被删/被提交都会返回 false）
    func isPendingChangelist(_ id: String) -> Bool? {
        guard !id.isEmpty, id != "default" else { return true }
        let r = runP4(["-vnet.maxwait=8", "-ztag", "describe", "-s", id])
        if r.stdout.contains("... status pending") { return true }
        if r.stdout.contains("... status submitted") || r.stderr.contains("no such changelist") { return false }
        return nil
    }

    /// 该文件是否已在 P4 版本库里被跟踪（决定能不能 `p4 edit`）。
    func isTracked(file: String) -> Bool {
        let r = runP4(["files", "-e", Self.escapeP4Path(file)])
        return r.ok && !r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func add(file: String, changelist: String) -> ShellResult {
        var args = ["add"]
        if !changelist.isEmpty { args += ["-c", changelist] }
        args.append(file)
        return runP4(args)
    }

    private func parseSetValue(_ line: String) -> String {
        let afterEq = line.split(separator: "=", maxSplits: 1).last.map(String.init) ?? ""
        let firstToken = afterEq.split(separator: " ").first.map(String.init) ?? afterEq
        return firstToken
    }

    private func strip(prefix: String, from s: String) -> String? {
        guard s.hasPrefix(prefix) else { return nil }
        return String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
    }

    private static func parseCreatedChangeId(from output: String) -> String? {
        for raw in output.split(separator: "\n") {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("Change "), line.hasSuffix(" created.") else { continue }
            let parts = line.split(separator: " ")
            if parts.count >= 2 { return String(parts[1]) }
        }
        return nil
    }
}
