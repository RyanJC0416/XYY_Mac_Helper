import Foundation
import SwiftUI

// MARK: - PSP 数据模型（与 Resources/psp/xyy_psp.py 对齐）

struct PspServerInfo: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let ssh_ip: String
    let ssh_port: Int
    let ssh_user: String
    let ssh_home: String
    let service_ip: String
    let service_port: Int

    var id: String { name }

    var shortAddress: String {
        service_port > 0 ? "\(service_ip):\(service_port)" : "\(ssh_ip):\(ssh_port)"
    }
}

struct PspButtonSpec: Codable, Identifiable, Hashable, Sendable {
    let text: String
    let command: String
    let row: Int
    let needs_para: Bool
    let use_stream: Bool

    var id: String { "\(row)::\(command)::\(text)" }
}

struct PspConfigResult: Codable, Sendable {
    let success: Bool
    let psp_dir: String
    let psp_dir_exists: Bool
    let project_name: String
    let cur_version: String
    let local_content_commit: String?
    let lock_user: String
    let last_server: String
    let servers: [PspServerInfo]
    let buttons: [PspButtonSpec]
    let res_paths_count: Int
    let commands_count: Int
}

struct PspVersionInfo: Codable, Equatable, Sendable {
    let branch: String?
    let cl: String?
    let cl_modified: Bool?
    let commit: String?
    let commit_short: String?
    let datetime: String?
    let datetime_short: String?
    let build_type: String?
    let build_type_short: String?
    let relfile: String?
    let res_file: String?
    let package_format: String?
    let project: String?

    var hasAnyField: Bool {
        !(branch ?? "").isEmpty
            || !(cl ?? "").isEmpty
            || !(commit_short ?? "").isEmpty
            || !(datetime ?? "").isEmpty
            || !(relfile ?? "").isEmpty
            || !(res_file ?? "").isEmpty
    }
}

struct PspStatusSnapshot: Codable, Equatable, Sendable {
    let success: Bool
    let server: String
    let connected: Bool
    let locked: Bool
    let lock_owner: String
    let lock_message: String
    let service_state: String
    let stopped_services: [String]?
    let status_raw: String
    let version_summary: String
    let version_info: PspVersionInfo?
    let version_raw: String
    let res_uploaded: Bool
    let local_cur_version: String
    let local_content_commit: String?
    let message: String?
}

struct PspLockRenewResult: Codable, Sendable {
    let success: Bool
    let locked: Bool
    let lock_owner: String
    let lock_user: String
    let lock_message: String
}

struct PspVersionItem: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let category: String
    var id: String { name }
}

struct PspVersionsListResult: Codable, Sendable {
    let success: Bool
    let items: [PspVersionItem]
    let count: Int
    let local_content_commit: String?
}

struct PspActorsListResult: Codable, Sendable {
    let success: Bool
    let items: [String]
    let count: Int
}

struct PspSimpleResult: Codable, Sendable {
    let success: Bool
    let message: String?
    let error: String?
}

struct PspLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let level: String
    let message: String
    let ts: String
    let isAgent: Bool

    init(level: String, message: String, ts: String, isAgent: Bool = false) {
        self.level = level
        self.message = message
        self.ts = ts
        self.isAgent = isAgent
    }

    var color: Color {
        switch level.uppercased() {
        case "OK": return .green
        case "WARN": return .orange
        case "FAIL", "ERROR": return .red
        case "RAW": return .secondary
        default: return isAgent ? .indigo : .primary
        }
    }
}

private struct PspStreamEnvelope: Decodable {
    let event: String
    let ts: String?
    let level: String?
    let message: String?
    let phase: String?
    let success: Bool?
    let server: String?
    let connected: Bool?
    let locked: Bool?
    let lock_owner: String?
    let lock_message: String?
    let service_state: String?
    let stopped_services: [String]?
    let status_raw: String?
    let version_summary: String?
    let version_info: PspVersionInfo?
    let version_raw: String?
    let res_uploaded: Bool?
    let local_cur_version: String?
    let local_content_commit: String?
    let error: String?
}

// MARK: - 进程桥接（支持 JSON 与流式事件 + 中止）

final class PspBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var activeProcess: Process?

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    static func scriptPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("psp/xyy_psp.py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/Resources/psp/xyy_psp.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        return nil
    }

    func runJSON<T: Decodable>(
        _ type: T.Type,
        workspace: String,
        subcommandArgs: [String]
    ) async throws -> T {
        guard let script = Self.scriptPath() else {
            throw NSError(domain: "XYYPsp", code: 1, userInfo: [NSLocalizedDescriptionKey: "App 包内缺少 psp/xyy_psp.py"])
        }
        let args = ["-u", script, "--workspace", workspace] + subcommandArgs
        let procEnv = P4Runtime.processEnvironment()
        let outData: Data = try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let out = outPipe.fileHandleForReading.readDataToEndOfFile()
            let err = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                if let simple = try? JSONDecoder().decode(PspSimpleResult.self, from: out),
                   let msg = simple.error ?? simple.message, !msg.isEmpty {
                    throw NSError(domain: "XYYPsp", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
                let txt = String(data: err, encoding: .utf8) ?? String(data: out, encoding: .utf8) ?? "PSP 命令失败"
                throw NSError(domain: "XYYPsp", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: txt.trimmingCharacters(in: .whitespacesAndNewlines)])
            }
            return out
        }.value

        return try JSONDecoder().decode(T.self, from: outData)
    }

    func runStream(
        workspace: String,
        subcommandArgs: [String],
        onLine: @escaping @Sendable (String) -> Void
    ) async -> Int32 {
        guard let script = Self.scriptPath() else {
            let err = #"{"event":"result","success":false,"message":"App 包内缺少 psp/xyy_psp.py"}"#
            onLine(err)
            return 1
        }
        let args = ["-u", script, "--workspace", workspace] + subcommandArgs
        let procEnv = P4Runtime.processEnvironment()
        return await Task.detached(priority: .userInitiated) { [weak self] () -> Int32 in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv
            let outPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = outPipe

            self?.withLock { self?.activeProcess = proc }
            do {
                try proc.run()
            } catch {
                self?.withLock { self?.activeProcess = nil }
                onLine(#"{"event":"result","success":false,"message":"启动进程失败"}"#)
                return 1
            }

            let handle = outPipe.fileHandleForReading
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: 0..<nl)
                    buffer.removeSubrange(0...nl)
                    if let text = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\r")),
                       !text.isEmpty {
                        onLine(text)
                    }
                }
            }
            if !buffer.isEmpty,
               let tail = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: .newlines),
               !tail.isEmpty {
                onLine(tail)
            }
            proc.waitUntilExit()
            let code = proc.terminationStatus
            self?.withLock { self?.activeProcess = nil }
            return code
        }.value
    }

    func cancelActive() {
        let proc = withLock { activeProcess }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

// MARK: - 主状态管理（PspStore）

@MainActor
final class PspStore: ObservableObject {
    @Published var config: PspConfigResult? = nil
    @Published var loadingConfig: Bool = false
    @Published var selectedServerName: String = ""

    @Published var status: PspStatusSnapshot? = nil
    @Published var isConnected: Bool = false
    @Published var isLocked: Bool = false
    @Published var lockOwner: String = ""
    @Published var lockMessage: String = ""
    @Published var serviceState: String = "unknown"
    @Published var stoppedServices: [String] = []

    @Published var isRunning: Bool = false
    @Published var currentTaskTitle: String = ""
    @Published var lastSuccess: Bool? = nil
    @Published var lastMessage: String? = nil

    @Published var versions: [PspVersionItem] = []
    @Published var loadingVersions: Bool = false
    @Published var versionsFetchedAt: Date? = nil
    @Published var versionsServer: String = ""
    @Published var localContentCommit: String = ""
    @Published var actors: [String] = []
    @Published var actorDumps: [String] = []
    @Published var loadingActors: Bool = false

    @Published var logs: [PspLogEntry] = []
    @Published var showLogDrawer: Bool = true
    @Published var alwaysOnTop: Bool = false

    @Published var noticeMessage: String? = nil
    @Published var noticeIsError: Bool = false

    private let bridge = PspBridge()
    private var noticeTask: Task<Void, Never>?
    private var lockHeartbeatTask: Task<Void, Never>?
    private var externalRefreshTask: Task<Void, Never>?
    private var activeWorkspace: String = ""
    private var lastAttemptedLock: Bool = false
    private static let maxLogs = 600

    var serverVersionInfo: PspVersionInfo? {
        status?.version_info
    }

    var serverVersionSummary: String {
        (status?.version_summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var serverCommitMatchesLocal: Bool? {
        let local = localContentCommit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let remote = (serverVersionInfo?.commit_short ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !local.isEmpty, !remote.isEmpty else { return nil }
        return remote.hasPrefix(local) || local.hasPrefix(remote)
    }

    func versionMatchesCurrentServer(_ versionName: String) -> Bool {
        guard let vi = serverVersionInfo else { return false }
        let clean = versionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        for cand in [vi.relfile ?? "", vi.res_file ?? ""] where !cand.isEmpty {
            if cand == clean || cand.replacingOccurrences(of: ".tar.gz", with: "") == clean {
                return true
            }
        }
        return false
    }

    var selectedServer: PspServerInfo? {
        config?.servers.first(where: { $0.name == selectedServerName })
    }

    var isServicePartial: Bool { serviceState == "partial" }

    var stoppedServicesSummary: String {
        guard !stoppedServices.isEmpty else { return "" }
        if stoppedServices.count <= 3 {
            return stoppedServices.joined(separator: ", ")
        }
        return "\(stoppedServices.prefix(3).joined(separator: ", ")) 等 \(stoppedServices.count) 个"
    }

    var serviceStateLabel: String {
        switch serviceState {
        case "running": return "运行中"
        case "partial":
            return stoppedServices.isEmpty ? "部分进程未运行" : "部分异常（\(stoppedServicesSummary) 已停止）"
        case "stopped": return "已停止"
        default: return isConnected ? "状态未知" : "未连接"
        }
    }

    var serviceStateColor: Color {
        switch serviceState {
        case "running": return .green
        case "partial": return .red
        case "stopped": return .orange
        default: return isConnected ? .blue : .secondary
        }
    }

    var buttonsByRow: [(row: Int, items: [PspButtonSpec])] {
        guard let list = config?.buttons, !list.isEmpty else { return [] }
        let grouped = Dictionary(grouping: list, by: \.row)
        return grouped.keys.sorted().map { ($0, grouped[$0] ?? []) }
    }

    func showNotice(_ message: String, isError: Bool = false) {
        noticeMessage = message
        noticeIsError = isError
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            if !Task.isCancelled {
                self?.noticeMessage = nil
            }
        }
    }

    func appendLog(level: String, message: String, ts: String? = nil, isAgent: Bool = false) {
        logs.append(PspLogEntry(level: level, message: message, ts: ts ?? Self.nowString(), isAgent: isAgent))
        if logs.count > Self.maxLogs {
            logs.removeFirst(logs.count - Self.maxLogs)
        }
    }

    func applyExternalAgentEvent(_ ev: AgentCliEvent, workspace: String) {
        let rawMsg = (ev.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let srv = (ev.server ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let msg: String
        if !rawMsg.isEmpty {
            if !srv.isEmpty && srv != selectedServerName && !rawMsg.contains(srv) {
                msg = "[\(srv)] \(rawMsg)"
            } else {
                msg = rawMsg
            }
        } else {
            msg = "PSP \(ev.action)\(srv.isEmpty ? "" : " (\(srv))")"
        }

        appendLog(level: ev.level ?? "INFO", message: msg, ts: ev.ts, isAgent: true)

        if ev.event == "result" || ev.event == "done" {
            if !isRunning {
                if let ok = ev.success { lastSuccess = ok }
                lastMessage = "[Agent] \(msg)"
            }
            let targetServer = srv.isEmpty ? selectedServerName : srv
            let shouldRefresh = ["upload", "service", "upgrade", "disconnect", "status"].contains(ev.action)
            if shouldRefresh && !workspace.isEmpty && !targetServer.isEmpty && targetServer == selectedServerName {
                externalRefreshTask?.cancel()
                externalRefreshTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.2))
                    guard !Task.isCancelled, let self else { return }
                    guard !self.isRunning, self.selectedServerName == targetServer else { return }
                    await self.connectAndStatus(workspace: workspace, lock: false)
                }
            }
        }
    }

    func clearLogs() {
        logs.removeAll()
        lastSuccess = nil
        lastMessage = nil
    }

    func cancelActiveTask() {
        bridge.cancelActive()
        appendLog(level: "WARN", message: "已发送中止信号停止本地等待（已发往服务器的远端命令可能仍在继续）")
    }

    // MARK: - Config & Connection

    func loadConfig(workspace: String) async {
        guard !workspace.isEmpty else {
            showNotice("请先在「设置」中配置 Unity 工程路径", isError: true)
            return
        }
        loadingConfig = true
        defer { loadingConfig = false }
        do {
            let cfg = try await bridge.runJSON(PspConfigResult.self, workspace: workspace, subcommandArgs: ["config", "--json"])
            self.config = cfg
            self.localContentCommit = (cfg.local_content_commit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if self.selectedServerName.isEmpty || !cfg.servers.contains(where: { $0.name == self.selectedServerName }) {
                self.selectedServerName = cfg.last_server.isEmpty ? (cfg.servers.first?.name ?? "") : cfg.last_server
            }
            if !cfg.psp_dir_exists {
                showNotice("未在工作区找到 client/dev/design/tools/psp_cs 目录", isError: true)
            }
        } catch {
            showNotice("读取 PSP 配置失败：\(error.localizedDescription)", isError: true)
        }
    }

    func switchServer(to serverName: String, workspace: String) async {
        let prev = selectedServerName
        stopLockHeartbeat()
        if !prev.isEmpty && prev != serverName && isLocked {
            // Best-effort release previous server lock so others don't wait 30s
            _ = try? await bridge.runJSON(PspSimpleResult.self, workspace: workspace, subcommandArgs: ["disconnect", "--server", prev, "--json"])
        }
        selectedServerName = serverName
        isConnected = false
        isLocked = false
        lockOwner = ""
        lockMessage = ""
        serviceState = "unknown"
        stoppedServices = []
        versions = []
        versionsFetchedAt = nil
        versionsServer = ""
        await connectAndStatus(workspace: workspace, lock: true)
    }

    func connectAndStatus(workspace: String, lock: Bool) async {
        guard !selectedServerName.isEmpty else {
            showNotice("请先选择一台目标服务器", isError: true)
            return
        }
        activeWorkspace = workspace
        lastAttemptedLock = lock
        let srv = selectedServerName
        var args = ["status", "--server", srv, "--stream"]
        if lock { args.append("--lock") }
        let ok = await runStreamingTask(
            workspace: workspace,
            title: lock ? "连接并锁服 \(srv)" : "刷新状态 \(srv)",
            args: args
        )
        if !ok {
            stopLockHeartbeat()
            isConnected = false
            isLocked = false
            serviceState = "unknown"
            stoppedServices = []
        }
    }

    func disconnect(workspace: String) async {
        guard !selectedServerName.isEmpty else { return }
        let srv = selectedServerName
        stopLockHeartbeat()
        _ = try? await bridge.runJSON(PspSimpleResult.self, workspace: workspace, subcommandArgs: ["disconnect", "--server", srv, "--json"])
        isConnected = false
        isLocked = false
        lockOwner = ""
        lockMessage = ""
        serviceState = "unknown"
        stoppedServices = []
        status = nil
        showNotice("已断开 \(srv) 并释放锁", isError: false)
    }

    private func startLockHeartbeat(workspace: String, server: String) {
        guard !workspace.isEmpty, !server.isEmpty else { return }
        lockHeartbeatTask?.cancel()
        // Server's `./lock-privsvr` grants a 30s lease; renew silently every 15s over ControlMaster
        lockHeartbeatTask = Task { [weak self] in
            var consecutiveErrors = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { break }
                guard self.isLocked, self.isConnected, self.selectedServerName == server else { break }
                do {
                    let res = try await self.bridge.runJSON(
                        PspLockRenewResult.self,
                        workspace: workspace,
                        subcommandArgs: ["lock-renew", "--server", server, "--json"]
                    )
                    guard !Task.isCancelled, self.selectedServerName == server else { break }
                    consecutiveErrors = 0
                    self.isLocked = res.locked
                    self.lockOwner = res.lock_owner
                    self.lockMessage = res.lock_message
                    if !res.locked {
                        self.appendLog(level: "WARN", message: "锁服心跳续期失败：\(res.lock_message)")
                        self.showNotice("服务器锁已失效：\(res.lock_message)", isError: true)
                        break
                    }
                } catch {
                    consecutiveErrors += 1
                    if consecutiveErrors >= 2 {
                        guard !Task.isCancelled, self.selectedServerName == server else { break }
                        self.isLocked = false
                        self.lockMessage = "续锁异常：\(error.localizedDescription)"
                        self.appendLog(level: "WARN", message: "锁服心跳连续失败，已标记为未锁服：\(error.localizedDescription)")
                        self.showNotice("锁服续期失败，请重新点击「重连锁服」", isError: true)
                        break
                    }
                }
            }
        }
    }

    private func stopLockHeartbeat() {
        lockHeartbeatTask?.cancel()
        lockHeartbeatTask = nil
    }

    // MARK: - Service & Upload & Combine

    func runServiceAction(workspace: String, action: String, label: String) async {
        guard requireServer() else { return }
        let ok = await runStreamingTask(
            workspace: workspace,
            title: "\(label) (\(selectedServerName))",
            args: ["service", "--server", selectedServerName, "--action", action, "--stream"]
        )
        if ok {
            await connectAndStatus(workspace: workspace, lock: false)
        }
    }

    func runCombineRes(workspace: String, force: Bool) async {
        guard !workspace.isEmpty else {
            showNotice("工作区路径为空", isError: true)
            return
        }
        var args = ["combine-res", "--stream"]
        if force { args.append("--force") }
        _ = await runStreamingTask(workspace: workspace, title: force ? "强制合并本地地形" : "合并本地地形", args: args)
    }

    func runUpload(workspace: String, mode: String, skipSchemaCheck: Bool, forceAll: Bool) async {
        guard requireServer() else { return }
        var args = ["upload", "--server", selectedServerName, "--mode", mode, "--stream"]
        if skipSchemaCheck { args.append("--skip-schema-check") }
        if forceAll { args.append("--force-all") }
        let titleMap = ["reload": "上传资源并热更", "restart": "上传资源并重启", "only": "仅上传差异资源"]
        let ok = await runStreamingTask(workspace: workspace, title: titleMap[mode] ?? "上传资源", args: args)
        if ok {
            await connectAndStatus(workspace: workspace, lock: false)
        }
    }

    // MARK: - Versions & Upgrade

    func versionMatchesLocalCommit(_ versionName: String) -> Bool {
        let commit = localContentCommit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commit.isEmpty else { return false }
        return versionName.contains("_\(commit)_")
    }

    func ensureFreshVersions(workspace: String, maxAgeSeconds: TimeInterval = 180) async {
        guard !selectedServerName.isEmpty, !loadingVersions, !isRunning else { return }
        let stale: Bool
        if versions.isEmpty || versionsServer != selectedServerName || versionsFetchedAt == nil {
            stale = true
        } else if let fetchedAt = versionsFetchedAt, Date().timeIntervalSince(fetchedAt) > maxAgeSeconds {
            stale = true
        } else {
            stale = false
        }
        if stale {
            await fetchVersions(workspace: workspace)
        }
    }

    func fetchVersions(workspace: String) async {
        guard requireServer() else { return }
        let targetServer = selectedServerName
        loadingVersions = true
        defer { loadingVersions = false }
        do {
            let res = try await bridge.runJSON(
                PspVersionsListResult.self,
                workspace: workspace,
                subcommandArgs: ["versions-list", "--server", targetServer, "--json"]
            )
            self.versions = res.items
            self.versionsFetchedAt = Date()
            self.versionsServer = targetServer
            if let commit = res.local_content_commit {
                self.localContentCommit = commit.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            showNotice("已拉取 \(res.count) 个服务器可选版本", isError: false)
        } catch {
            showNotice("获取版本列表失败：\(error.localizedDescription)", isError: true)
        }
    }

    func runUpgrade(workspace: String, mode: String, version: String) async {
        guard requireServer() else { return }
        let v = version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else {
            showNotice("请先在版本列表中选中一个版本", isError: true)
            return
        }
        let labelMap = ["keep": "不删档更新", "wipe": "删档更新", "auto": "删档更新并自动上传重启", "hot": "热更新"]
        let ok = await runStreamingTask(
            workspace: workspace,
            title: "\(labelMap[mode] ?? "更新") \(v)",
            args: ["upgrade", "--server", selectedServerName, "--mode", mode, "--version", v, "--stream"]
        )
        if ok {
            await connectAndStatus(workspace: workspace, lock: false)
        }
    }

    // MARK: - Actors, Time, DB, Dynamic Commands & Exec

    func fetchActors(workspace: String) async {
        guard requireServer() else { return }
        loadingActors = true
        defer { loadingActors = false }
        do {
            async let actRes = bridge.runJSON(
                PspActorsListResult.self,
                workspace: workspace,
                subcommandArgs: ["actors-list", "--server", selectedServerName, "--json"]
            )
            async let dumpRes = bridge.runJSON(
                PspActorsListResult.self,
                workspace: workspace,
                subcommandArgs: ["actors-list", "--server", selectedServerName, "--dumps", "--json"]
            )
            let (a, d) = try await (actRes, dumpRes)
            self.actors = a.items
            self.actorDumps = d.items
            showNotice("已刷新：本服角色 \(a.count) 个 · 已拷贝存档 \(d.count) 个", isError: false)
        } catch {
            showNotice("拉取角色列表失败：\(error.localizedDescription)", isError: true)
        }
    }

    func runCommand(workspace: String, name: String, para: String = "", title: String? = nil) async {
        guard requireServer() else { return }
        var args = ["cmd-run", "--server", selectedServerName, "--name", name, "--stream"]
        if !para.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--para", para])
        }
        _ = await runStreamingTask(workspace: workspace, title: title ?? "执行 \(name)", args: args)
    }

    func runExec(workspace: String, script: String) async {
        guard requireServer() else { return }
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showNotice("请先输入要执行的服务器 Shell 命令", isError: true)
            return
        }
        _ = await runStreamingTask(
            workspace: workspace,
            title: "执行远端 Shell 命令",
            args: ["exec", "--server", selectedServerName, "--script", trimmed, "--stream"]
        )
    }

    // MARK: - Streaming Core

    private func requireServer() -> Bool {
        if selectedServerName.isEmpty {
            showNotice("请先选择一台目标服务器", isError: true)
            return false
        }
        if isRunning {
            showNotice("已有 PSP 任务正在执行（\(currentTaskTitle)），请等待完成或中止后再试", isError: true)
            return false
        }
        return true
    }

    private func runStreamingTask(workspace: String, title: String, args: [String]) async -> Bool {
        guard !isRunning else {
            showNotice("已有 PSP 任务正在执行（\(currentTaskTitle)）", isError: true)
            return false
        }
        isRunning = true
        currentTaskTitle = title
        lastSuccess = nil
        lastMessage = nil
        appendLog(level: "INFO", message: "▶ \(title)")

        let code = await bridge.runStream(workspace: workspace, subcommandArgs: args) { [weak self] line in
            Task { @MainActor [weak self] in
                self?.handleStreamLine(line)
            }
        }

        if isRunning {
            isRunning = false
            currentTaskTitle = ""
            if lastSuccess == nil {
                lastSuccess = (code == 0)
                if code != 0 {
                    let msg = "任务异常退出（exit=\(code)）"
                    lastMessage = msg
                    appendLog(level: "FAIL", message: msg)
                    showNotice(msg, isError: true)
                }
            }
        }
        return lastSuccess == true
    }

    private func handleStreamLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let env = try? JSONDecoder().decode(PspStreamEnvelope.self, from: data) else {
            appendLog(level: "RAW", message: line)
            return
        }
        switch env.event {
        case "log":
            appendLog(level: env.level ?? "INFO", message: env.message ?? "", ts: env.ts)
        case "status":
            let snap = PspStatusSnapshot(
                success: env.success ?? true,
                server: env.server ?? selectedServerName,
                connected: env.connected ?? true,
                locked: env.locked ?? isLocked,
                lock_owner: env.lock_owner ?? lockOwner,
                lock_message: env.lock_message ?? lockMessage,
                service_state: env.service_state ?? "unknown",
                stopped_services: env.stopped_services ?? [],
                status_raw: env.status_raw ?? "",
                version_summary: env.version_summary ?? "",
                version_info: env.version_info,
                version_raw: env.version_raw ?? "",
                res_uploaded: env.res_uploaded ?? false,
                local_cur_version: env.local_cur_version ?? (config?.cur_version ?? ""),
                local_content_commit: env.local_content_commit,
                message: env.message
            )
            self.status = snap
            if let lc = env.local_content_commit?.trimmingCharacters(in: .whitespacesAndNewlines), !lc.isEmpty {
                self.localContentCommit = lc
            }
            self.isConnected = snap.connected
            self.isLocked = snap.locked
            self.lockOwner = snap.lock_owner
            self.lockMessage = snap.lock_message
            self.serviceState = snap.service_state
            self.stoppedServices = snap.stopped_services ?? []
            if snap.locked {
                startLockHeartbeat(workspace: activeWorkspace, server: snap.server)
            } else {
                stopLockHeartbeat()
            }
        case "result":
            isRunning = false
            currentTaskTitle = ""
            let ok = env.success ?? false
            lastSuccess = ok
            let msg = env.error ?? env.message ?? (ok ? "执行完成" : "执行失败")
            lastMessage = msg
            if let st = env.service_state, !st.isEmpty {
                serviceState = st
                stoppedServices = env.stopped_services ?? (st == "partial" ? stoppedServices : [])
            }
            let lockFailed = lastAttemptedLock && (env.locked == false)
            let partialStopped = (env.service_state ?? serviceState) == "partial"
            lastAttemptedLock = false
            showNotice(msg, isError: !ok || lockFailed || partialStopped)
        default:
            break
        }
    }

    private static func nowString() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}
