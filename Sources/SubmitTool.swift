import Foundation
import SwiftUI

// MARK: - 灵枢 · 提交工具数据模型（与 Resources/submit/xyy_submit.py 对齐）

struct SubmitEnvPreset: Codable, Identifiable, Hashable {
    let name: String
    let p4port: String
    let check_server_url: String
    var id: String { name }
}

struct SubmitReconcilePreset: Codable, Identifiable, Hashable {
    let name: String
    let descriptionTemplate: String
    let include_paths: [String]
    let is_custom: Bool?
    var id: String { name }
}

struct SubmitWorkspaceItem: Codable, Identifiable, Hashable {
    let name: String
    let root: String
    let stream: String
    let host: String?
    let line_end: String?
    let is_local_host: Bool?
    var id: String { name }

    var isLocal: Bool {
        if let local = is_local_host { return local }
        return root.hasPrefix("/")
    }

    var streamShort: String {
        let s = stream.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "经典视图" }
        return s.split(separator: "/").last.map(String.init) ?? s
    }

    var pickerLabel: String {
        let loc = isLocal ? "本机" : ((host?.isEmpty == false) ? host! : "跨机")
        return "\(name) · \(streamShort) [\(loc)]"
    }
}

struct SubmitInfoResult: Codable {
    let p4_connected: Bool
    let p4port: String
    let p4user: String
    let p4client: String
    let client_root: String
    let client_stream: String
    let stream_root: String
    let matched_env: String
    let check_server_url: String
    let check_server_ok: Bool
    let check_server_error: String
    let queue_total: Int
    let env_presets: [SubmitEnvPreset]
    let reconcile_presets: [SubmitReconcilePreset]
    let workspaces: [SubmitWorkspaceItem]
}

struct SubmitCLSummary: Codable, Identifiable, Hashable {
    let cl: String
    let description: String
    let status: String
    let opened_count: Int
    let shelved_count: Int
    let stale_count: Int
    let unresolved_count: Int

    var id: String { cl }
    var shortDesc: String {
        let one = description.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        if one.isEmpty { return "（无描述）" }
        return one.count > 44 ? String(one.prefix(44)) + "…" : one
    }
}

struct SubmitCLListResult: Codable {
    let cls: [SubmitCLSummary]
    let resolved_depots: [String]?
}

struct SubmitFileItem: Codable, Identifiable, Hashable {
    let depotFile: String
    let streamPath: String
    let clientFile: String
    let action: String
    let type: String
    let haveRev: String
    let headRev: String
    let stale: Bool
    let unresolved: Bool
    let otherOpen: String

    var id: String { depotFile }
    var fileName: String { (streamPath as NSString).lastPathComponent }
}

struct SubmitShelvedItem: Codable, Identifiable, Hashable {
    let depotFile: String
    let streamPath: String
    let action: String
    let type: String
    var id: String { depotFile }
}

struct SubmitRuleCheckItem: Codable, Identifiable, Hashable {
    let priority: Int
    let check_name: String
    let matched_count: Int?
    let cmd: String?
    let jenkins_job: String?

    var id: String { "\(priority)::\(check_name)" }
}

struct SubmitConflictItem: Codable, Identifiable, Hashable {
    let check_name: String
    let trigger_files: [String]
    let forbidden_files: [String]
    let message: String
    var id: String { check_name + message }
}

struct SubmitRulePreview: Codable {
    let local_checks: [SubmitRuleCheckItem]
    let server_checks: [SubmitRuleCheckItem]
    let auto_submit_checks: [SubmitRuleCheckItem]
    let conflict_checks: [SubmitConflictItem]
    let rules_source: String?
    let rules_error: String?
}

struct SubmitCLDetail: Codable {
    let cl: String
    let description: String
    let opened: [SubmitFileItem]
    let shelved: [SubmitShelvedItem]
    let rule_preview: SubmitRulePreview
    let warnings: [String]
    let client_root: String
}

struct SubmitReconcileItem: Codable, Identifiable, Hashable {
    let depotFile: String
    let streamPath: String
    let clientFile: String
    let action: String
    let type: String
    let is_binary_artifact: Bool

    var id: String { depotFile }
    var fileName: String { (streamPath as NSString).lastPathComponent }
}

struct SubmitReconcilePreviewResult: Codable {
    let search_paths: [String]
    let items: [SubmitReconcileItem]
}

struct SubmitActionResult: Codable {
    let success: Bool
    let cl: String?
    let count: Int?
    let updated_count: Int?
    let updated_sample: [String]?
    let warnings: [String]?
    let backup_dir: String?
    let submitted_cl: String?
    let task_id: String?
    let message: String?
    let error: String?
}

struct SubmitSyncConflictItem: Codable, Identifiable, Hashable {
    let depotFile: String
    let streamPath: String
    let clientFile: String
    let rev: String
    var reason: String
    let raw_message: String
    let is_opened: Bool
    let opened_action: String
    let opened_cl: String

    var id: String { depotFile.isEmpty ? clientFile : depotFile }
    var fileName: String { (streamPath as NSString).lastPathComponent }
}

struct SubmitSyncForceFailedItem: Codable, Identifiable, Hashable {
    let depotFile: String
    let reason: String
    var id: String { depotFile }
}

struct SubmitSyncForceResult: Codable {
    let success: Bool
    let succeeded: [String]
    let failed: [SubmitSyncForceFailedItem]
    let updated_count: Int
    let backup_dir: String?
    let message: String?
    let error: String?
}

struct SubmitCheckJob: Codable, Identifiable, Equatable {
    let check_name: String
    let jenkins_job: String
    let status: String
    let build_id: String
    let console_url: String
    let error: String

    var id: String { "\(check_name)::\(jenkins_job)" }
}

// MARK: - Release 合入 (P4 Merge) 数据模型

struct MergeStreamItem: Codable, Identifiable, Hashable {
    let stream: String
    let name: String
    let type: String
    let parent: String
    let options: String
    let update: Int
    var id: String { stream }
}

struct MergeMetaResult: Codable {
    let success: Bool
    let p4user: String
    let local_host: String
    let main_client: String
    let main_root: String
    let main_stream: String
    let default_merge_parent_dir: String
    let source_streams: [MergeStreamItem]
    let target_streams: [MergeStreamItem]
    let workspaces: [SubmitWorkspaceItem]
}

struct MergeCreateClientResult: Codable {
    let success: Bool
    let client: SubmitWorkspaceItem?
    let message: String?
    let error: String?
}

struct MergeCandidateItem: Codable, Identifiable, Hashable {
    let cl: String
    let user: String
    let client: String
    let time: Int
    let date_str: String
    let desc: String
    let short_desc: String
    let has_tapd: Bool
    let tapd_tags: [String]
    let merge_status: String   // merged | pending | unmerged | unknown
    let pending_cl: String
    let is_mine: Bool
    var id: String { cl }
}

struct MergeCandidatesResult: Codable {
    let success: Bool
    let source_stream: String
    let target_stream: String
    let target_client: String
    let interchanges_ok: Bool
    let interchanges_error: String
    let elapsed_ms: Int
    let items: [MergeCandidateItem]
}

struct MergePreflightFileItem: Codable, Identifiable, Hashable {
    let depotFile: String
    let targetDepotFile: String
    let relPath: String
    let action: String
    let rev: Int
    let type: String
    let targetHeadRev: Int
    let lastIntegratedFromRev: Int
    let alreadyIntegrated: Bool
    let hasIntermediateGap: Bool
    let gapNote: String
    let isBinary: Bool
    let binaryPiggybackRisk: Bool
    let isBtAsset: Bool
    let isOverlap: Bool
    var id: String { "\(depotFile)#\(rev)" }
    var fileName: String { (relPath as NSString).lastPathComponent }
}

struct MergePreflightCLReport: Codable, Identifiable, Hashable {
    let cl: String
    let user: String
    let desc: String
    let has_tapd: Bool
    let tapd_tags: [String]
    let preview_merge_desc: String
    let excluded_art_only: Int
    let files: [MergePreflightFileItem]
    var id: String { cl }
}

struct MergePreflightResult: Codable {
    let success: Bool
    let can_proceed: Bool
    let mode: String
    let source_stream: String
    let target_stream: String
    let target_client: String
    let target_root: String
    let ordered_cls: [String]
    let blocking_errors: [String]
    let warnings: [String]
    let overlap_files: [String]
    let excluded_art_only_count: Int
    let existing_opened_count: Int
    let cl_reports: [MergePreflightCLReport]
}

struct SubmitLogEntry: Identifiable, Equatable {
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
        case "OK": return Color.green
        case "WARN": return Color.orange
        case "FAIL", "ERROR": return Color.red
        default: return isAgent ? Color.indigo : Color.primary
        }
    }
}

private struct SubmitStreamEnvelope: Decodable {
    let event: String
    let level: String?
    let message: String?
    let ts: String?
    let phase: String?
    let can_cancel: Bool?
    let total: Int?
    let position: Int?
    let checks: [SubmitCheckJob]?
    let submits: [SubmitCheckJob]?
    let task_status: String?
    let task_id: String?
    let diffs: [String]?
    let success: Bool?
    let submitted_cl: String?
    let updated_count: Int?
    let conflict_files: [SubmitSyncConflictItem]?
}

// MARK: - 独立提交日志与检查面板状态

@MainActor
final class SubmitLogStore: ObservableObject {
    @Published var logs: [SubmitLogEntry] = []
    @Published var isRunning: Bool = false
    @Published var phase: String = "idle"
    @Published var canCancel: Bool = false
    @Published var queueText: String = ""
    @Published var taskId: String = ""
    @Published var checks: [SubmitCheckJob] = []
    @Published var submits: [SubmitCheckJob] = []
    @Published var consistencyDiffs: [String] = []
    @Published var lastSuccess: Bool? = nil
    @Published var lastMessage: String? = nil
    @Published var syncConflicts: [SubmitSyncConflictItem] = []
    @Published var syncUpdatedCount: Int = 0
    @Published var hasCompletedSync: Bool = false

    private static let maxLines = 400

    func beginRun(initialMessage: String) {
        isRunning = true
        phase = "starting"
        canCancel = true
        queueText = ""
        taskId = ""
        checks = []
        submits = []
        consistencyDiffs = []
        lastSuccess = nil
        lastMessage = nil
        logs = [SubmitLogEntry(level: "INFO", message: initialMessage, ts: Self.nowString())]
    }

    func beginSyncRun(initialMessage: String) {
        syncConflicts = []
        syncUpdatedCount = 0
        hasCompletedSync = false
        beginRun(initialMessage: initialMessage)
    }

    func removeSyncConflicts(_ depotFiles: Set<String>) {
        guard !depotFiles.isEmpty else { return }
        var lowered = Set<String>()
        for f in depotFiles {
            lowered.insert(f.lowercased())
            lowered.insert(P4Runtime.unescapeP4Path(f).lowercased())
        }
        syncConflicts.removeAll { item in
            lowered.contains(item.depotFile.lowercased())
                || lowered.contains(P4Runtime.unescapeP4Path(item.depotFile).lowercased())
                || lowered.contains(item.id.lowercased())
        }
    }

    func markSyncConflictFailed(depotFile: String, reason: String) {
        let low = depotFile.lowercased()
        let unescLow = P4Runtime.unescapeP4Path(depotFile).lowercased()
        if let idx = syncConflicts.firstIndex(where: {
            $0.depotFile.lowercased() == low
                || P4Runtime.unescapeP4Path($0.depotFile).lowercased() == unescLow
                || $0.id.lowercased() == low
        }) {
            syncConflicts[idx].reason = reason
        }
    }

    func appendLog(level: String, message: String, ts: String? = nil, isAgent: Bool = false) {
        logs.append(SubmitLogEntry(level: level, message: message, ts: ts ?? Self.nowString(), isAgent: isAgent))
        if logs.count > Self.maxLines {
            logs.removeFirst(logs.count - Self.maxLines)
        }
    }

    func applyExternalAgentEvent(_ ev: AgentCliEvent) {
        let msg = (ev.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let display = msg.isEmpty ? "xyy-submit \(ev.action)" : msg
        appendLog(level: ev.level ?? "INFO", message: display, ts: ev.ts, isAgent: true)
        if (ev.event == "result" || ev.event == "done"), !isRunning {
            if let ok = ev.success { lastSuccess = ok }
            lastMessage = "[Agent] \(display)"
        }
    }

    func clear() {
        logs.removeAll()
        consistencyDiffs.removeAll()
        checks.removeAll()
        submits.removeAll()
        queueText = ""
        lastSuccess = nil
        lastMessage = nil
    }

    fileprivate func applyEventLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let env = try? JSONDecoder().decode(SubmitStreamEnvelope.self, from: data) else {
            appendLog(level: "INFO", message: line)
            return
        }
        switch env.event {
        case "log":
            appendLog(level: env.level ?? "INFO", message: env.message ?? "", ts: env.ts)
        case "state":
            phase = env.phase ?? phase
            if let cc = env.can_cancel { canCancel = cc }
        case "queue":
            let tot = env.total ?? 0
            let pos = env.position ?? 0
            queueText = pos > 0 ? "排队中：第 \(pos) / \(tot) 位" : "排队总数：\(tot)"
        case "checks":
            if let c = env.checks { checks = c }
            if let s = env.submits { submits = s }
            if let tid = env.task_id { taskId = tid }
            if let st = env.task_status, st != "queued" { queueText = "" }
        case "consistency_diff":
            consistencyDiffs = env.diffs ?? []
        case "sync_conflicts":
            if let cf = env.conflict_files { syncConflicts = cf }
            if let uc = env.updated_count { syncUpdatedCount = uc }
        case "result":
            isRunning = false
            canCancel = false
            phase = (env.success == true) ? "done" : "failed"
            lastSuccess = env.success
            lastMessage = env.message
            queueText = ""
            if let cf = env.conflict_files { syncConflicts = cf }
            if let uc = env.updated_count {
                syncUpdatedCount = uc
                hasCompletedSync = true
            }
        default:
            break
        }
    }

    func finishUnexpected(exitCode: Int32, fallbackMessage: String? = nil) {
        if isRunning {
            isRunning = false
            canCancel = false
            phase = exitCode == 0 ? "done" : "failed"
            lastSuccess = (exitCode == 0)
            if let fm = fallbackMessage, !fm.isEmpty {
                lastMessage = fm
                appendLog(level: exitCode == 0 ? "OK" : "FAIL", message: fm)
            }
        }
    }

    private static func nowString() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }
}

// MARK: - 共享提交工具核心桥接

final class SubmitBridge {
    private let lock = NSLock()
    private var activeProcess: Process?
    private var activeStdin: Pipe?

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    static func scriptPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("submit/xyy_submit.py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/Resources/submit/xyy_submit.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        return nil
    }

    static func globalArgs(
        script: String,
        workspace: String,
        port: String?,
        user: String?,
        client: String?,
        checkServer: String?
    ) -> [String] {
        var args = ["-u", script, "--workspace", workspace]
        if let port, !port.isEmpty { args.append(contentsOf: ["--port", port]) }
        if let user, !user.isEmpty { args.append(contentsOf: ["--user", user]) }
        if let client, !client.isEmpty { args.append(contentsOf: ["--client", client]) }
        if let checkServer, !checkServer.isEmpty { args.append(contentsOf: ["--check-server", checkServer]) }
        return args
    }

    func runJSON<T: Decodable>(
        _ type: T.Type,
        workspace: String,
        port: String? = nil,
        user: String? = nil,
        client: String? = nil,
        checkServer: String? = nil,
        subcommandArgs: [String]
    ) async throws -> T {
        guard let script = Self.scriptPath() else {
            throw NSError(domain: "XYYSubmit", code: 1, userInfo: [NSLocalizedDescriptionKey: "App 包内缺少 submit/xyy_submit.py"])
        }
        let args = Self.globalArgs(
            script: script,
            workspace: workspace,
            port: port,
            user: user,
            client: client,
            checkServer: checkServer
        ) + subcommandArgs

        let procEnv = P4Runtime.processEnvironment(port: port, client: client, user: user)
        let outData = try await Task.detached(priority: .userInitiated) { () -> Data in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv
            let outPipe = Pipe()
            let errPipe = Pipe()
            let nullIn = Pipe()
            nullIn.fileHandleForWriting.closeFile()
            proc.standardInput = nullIn
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let out = outPipe.fileHandleForReading.readDataToEndOfFile()
            let err = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                if let actionErr = try? JSONDecoder().decode(SubmitActionResult.self, from: out),
                   let msg = actionErr.error ?? actionErr.message, !msg.isEmpty {
                    throw NSError(domain: "XYYSubmit", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
                let txt = String(data: err, encoding: .utf8) ?? String(data: out, encoding: .utf8) ?? "Command failed"
                throw NSError(domain: "XYYSubmit", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: txt.trimmingCharacters(in: .whitespacesAndNewlines)])
            }
            return out
        }.value

        return try JSONDecoder().decode(T.self, from: outData)
    }

    func runStream(
        workspace: String,
        port: String? = nil,
        user: String? = nil,
        client: String? = nil,
        checkServer: String? = nil,
        subcommandArgs: [String],
        store: SubmitLogStore
    ) async -> Int32 {
        guard let script = Self.scriptPath() else {
            await store.appendLog(level: "FAIL", message: "App 包内缺少 submit/xyy_submit.py")
            await store.finishUnexpected(exitCode: 1, fallbackMessage: "缺少脚本")
            return 1
        }
        let args = Self.globalArgs(
            script: script,
            workspace: workspace,
            port: port,
            user: user,
            client: client,
            checkServer: checkServer
        ) + subcommandArgs

        let procEnv = P4Runtime.processEnvironment(port: port, client: client, user: user)
        return await Task.detached(priority: .userInitiated) { [weak self] () -> Int32 in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv
            let inPipe = Pipe()
            let outPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = outPipe

            self?.withLock {
                self?.activeProcess = proc
                self?.activeStdin = inPipe
            }

            do {
                try proc.run()
            } catch {
                self?.withLock {
                    self?.activeProcess = nil
                    self?.activeStdin = nil
                }
                Task { @MainActor in
                    store.finishUnexpected(exitCode: 1, fallbackMessage: error.localizedDescription)
                }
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
                        Task { @MainActor in store.applyEventLine(text) }
                    }
                }
            }
            if !buffer.isEmpty,
               let tail = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: .newlines),
               !tail.isEmpty {
                Task { @MainActor in store.applyEventLine(tail) }
            }
            proc.waitUntilExit()
            let code = proc.terminationStatus

            self?.withLock {
                self?.activeProcess = nil
                self?.activeStdin = nil
            }
            Task { @MainActor in
                store.finishUnexpected(
                    exitCode: code,
                    fallbackMessage: code == 0 ? nil : "任务异常退出（exit=\(code)）"
                )
            }
            return code
        }.value
    }

    func cancelActiveTask() {
        let pipe = withLock { activeStdin }
        if let pipe, let data = "{\"action\":\"cancel\"}\n".data(using: .utf8) {
            try? pipe.fileHandleForWriting.write(contentsOf: data)
        }
    }

    func terminateIfRunning() {
        let (proc, pipe) = withLock { () -> (Process?, Pipe?) in
            let p = activeProcess
            let ip = activeStdin
            activeProcess = nil
            activeStdin = nil
            return (p, ip)
        }
        if let pipe, let data = "{\"action\":\"cancel\"}\n".data(using: .utf8) {
            try? pipe.fileHandleForWriting.write(contentsOf: data)
            try? pipe.fileHandleForWriting.close()
        }
        if let proc, proc.isRunning {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) {
                if proc.isRunning { proc.terminate() }
            }
        }
    }

    static func writeTempJSON(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [])
        let path = NSTemporaryDirectory() + "xyy_submit_\(UUID().uuidString).json"
        try data.write(to: URL(fileURLWithPath: path))
        return path
    }
}
