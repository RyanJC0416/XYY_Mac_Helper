import Foundation
import SwiftUI
import AppKit

// MARK: - Mac 本地构建数据模型（与 Resources/launcher/mac_local_build.py 对齐）

enum LocalBuildMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case incremental
    case full

    var id: String { rawValue }
    var label: String {
        switch self {
        case .incremental: return "增量构建"
        case .full: return "全量构建"
        }
    }
}

enum LocalThermalProfile: String, CaseIterable, Identifiable, Hashable, Sendable {
    case silent = "silent"
    case balanced = "balanced"
    case fullSpeed = "full_speed"

    var id: String { rawValue }
    static let defaultProfile: LocalThermalProfile = .silent

    init(normalizing raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "balanced", "mid", "medium":
            self = .balanced
        case "full_speed", "full", "max", "unthrottled":
            self = .fullSpeed
        default:
            self = .silent
        }
    }

    var label: String {
        switch self {
        case .silent: return "静音能效核 (推荐)"
        case .balanced: return "折中档"
        case .fullSpeed: return "满速"
        }
    }

    var shortLabel: String {
        switch self {
        case .silent: return "静音能效核"
        case .balanced: return "折中档"
        case .fullSpeed: return "满速"
        }
    }

    var detail: String {
        switch self {
        case .silent: return "默认推荐 · taskpolicy -b -p（仅能效核低噪运行 · PRI=4，支持随时热切回满速）"
        case .balanced: return "主进程 taskpolicy -B -t 2 -l 3 / 子进程 -t 3 -l 4（中档功耗）"
        case .fullSpeed: return "不限速 · taskpolicy -B -t 0 -l 0（全核满载 · PRI=31，高风扇负载）"
        }
    }

    var badgeColor: Color {
        switch self {
        case .silent: return .green
        case .balanced: return .blue
        case .fullSpeed: return .orange
        }
    }
}

enum LocalBuildPhase: String, CaseIterable, Identifiable, Codable, Sendable {
    case assetImport = "asset_import"
    case hybridCLR = "hybridclr"
    case xassetShader = "xasset_shader"
    case il2cppClang = "il2cpp_clang"
    case archive = "archive"

    var id: String { rawValue }

    var index: Int {
        switch self {
        case .assetImport: return 1
        case .hybridCLR: return 2
        case .xassetShader: return 3
        case .il2cppClang: return 4
        case .archive: return 5
        }
    }

    var title: String {
        switch self {
        case .assetImport: return "资产导入"
        case .hybridCLR: return "HybridCLR"
        case .xassetShader: return "xasset AB & Shader"
        case .il2cppClang: return "IL2CPP & Clang"
        case .archive: return "归档"
        }
    }
}

enum LocalCleanupCategory: String, CaseIterable, Identifiable, Sendable {
    case oldPlayers = "old_players"
    case logs = "logs"
    case tempCache = "temp_cache"
    case library = "library"

    var id: String { rawValue }
}

struct LocalBuildVolumeInfo: Codable, Equatable, Sendable {
    let mounted: Bool
    let mount_point: String
    let volume_name: String
    let filesystem: String
    let total_bytes: Int64
    let used_bytes: Int64
    let available_bytes: Int64
    let workspace_bytes: Int64
}

struct LocalBuildDirStat: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let rel_path: String
    let abs_path: String
    let exists: Bool
    let size_bytes: Int64
    let item_count: Int
    let locked_by_active_build: Bool
    let clean_category: String?
}

struct LocalBuildArtifact: Codable, Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let package_dir: String?
    let name: String
    let kind: String
    let package_name: String
    let cl: String?
    let build_timestamp: String?
    let modified_iso: String
    let size_bytes: Int64
    let is_running: Bool
    let is_lan_shared: Bool
}

struct LocalActiveBuildState: Codable, Equatable, Sendable {
    let running: Bool
    let external: Bool
    let pid: Int?
    let child_pids: [Int]
    let command: String?
    let log_path: String?
    let phase: String
    let phase_index: Int?
    let phase_label: String
    let fraction: Double?
    let imported_count: Int?
    let step_done: Int?
    let step_total: Int?
    let log_age_sec: Int?
    let library_bytes: Int64?
    let elapsed_sec: Int
    let started_at: String?
    let detected_thermal: String?
    let cl: String?
    let package_name: String?
    let log_tail: [String]
}

struct LocalBuildSummary: Codable, Equatable, Sendable {
    let success: Bool
    let package_name: String
    let cl: String?
    let build_timestamp: String?
    let mode: String
    let thermal: String
    let duration_sec: Int
    let finished_at: String
    let app_path: String?
    let archive_path: String?
    let size_bytes: Int64
    let log_path: String?
    let error_message: String?
}

struct LocalBuildStatusResult: Codable, Equatable, Sendable {
    let success: Bool
    let build_workspace: String
    let unity_dir: String?
    let workspace_valid: Bool
    let resolved_script_path: String?
    let current_cl: String?
    let volume: LocalBuildVolumeInfo?
    let directories: [LocalBuildDirStat]
    let artifacts: [LocalBuildArtifact]
    let active_build: LocalActiveBuildState
    let last_summary: LocalBuildSummary?
    let error: String?
}

struct LocalBuildCleanResult: Codable, Equatable, Sendable {
    let success: Bool
    let category: String?
    let freed_bytes: Int64?
    let deleted_items: [String]?
    let skipped_items: [String]?
    let message: String?
    let error: String?
}

struct LocalBuildThermalResult: Codable, Equatable, Sendable {
    let success: Bool
    let thermal: String?
    let label: String?
    let main_pid: Int?
    let applied_pids: [Int]?
    let message: String?
    let error: String?
}

private struct LocalBuildStreamEnvelope: Decodable {
    let event: String
    let ts: String?
    let level: String?
    let message: String?
    let success: Bool?
    let error: String?
    let phase: String?
    let phase_label: String?
    let fraction: Double?
    let current_file: String?
    let package_name: String?
    let cl: String?
    let build_timestamp: String?
    let app_path: String?
    let archive_path: String?
    let elapsed_sec: Int?
}

// MARK: - 独立进程桥接（与 LauncherBridge / LanHostBridge 解耦）

final class LocalBuildBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var streamProcess: Process?
    private var generation: UInt64 = 0

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func runJSON<T: Decodable>(_ type: T.Type, subcommandArgs: [String]) async throws -> T {
        guard let script = LauncherBridge.scriptPath() else {
            throw NSError(domain: "XYYLocalBuild", code: 1, userInfo: [NSLocalizedDescriptionKey: "App 包内缺少 launcher/xyy_launcher.py"])
        }
        let args = ["-u", script, "--workspace", ""] + subcommandArgs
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
                if let simple = try? JSONDecoder().decode(LauncherSimpleResult.self, from: out),
                   let msg = simple.error ?? simple.message, !msg.isEmpty {
                    throw NSError(domain: "XYYLocalBuild", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
                let txt = String(data: err, encoding: .utf8) ?? String(data: out, encoding: .utf8) ?? "本地构建命令执行失败"
                throw NSError(domain: "XYYLocalBuild", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: txt.trimmingCharacters(in: .whitespacesAndNewlines)])
            }
            return out
        }.value

        return try JSONDecoder().decode(T.self, from: outData)
    }

    func runBuildStream(
        subcommandArgs: [String],
        onLine: @escaping @Sendable (String) -> Void
    ) async -> Int32 {
        guard let script = LauncherBridge.scriptPath() else {
            onLine(#"{"event":"result","success":false,"message":"App 包内缺少 launcher/xyy_launcher.py"}"#)
            return 1
        }
        let myGen: UInt64 = withLock {
            generation &+= 1
            return generation
        }
        let args = ["-u", script, "--workspace", ""] + subcommandArgs
        let procEnv = P4Runtime.processEnvironment()
        return await Task.detached(priority: .userInitiated) { [weak self] () -> Int32 in
            guard let self else { return 1 }
            let isCurrent: () -> Bool = { self.withLock { self.generation == myGen } }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv
            let outPipe = Pipe()
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = outPipe
            proc.standardError = outPipe

            let registered = self.withLock { () -> Bool in
                guard self.generation == myGen else { return false }
                self.streamProcess = proc
                return true
            }
            guard registered else { return 130 }

            do {
                try proc.run()
            } catch {
                self.withLock {
                    if self.generation == myGen { self.streamProcess = nil }
                }
                onLine(#"{"event":"result","success":false,"message":"启动构建子进程失败"}"#)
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
                       !text.isEmpty, isCurrent() {
                        onLine(text)
                    }
                }
            }
            if !buffer.isEmpty,
               let tail = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: .newlines),
               !tail.isEmpty, isCurrent() {
                onLine(tail)
            }
            proc.waitUntilExit()
            let code = proc.terminationStatus
            self.withLock {
                if self.generation == myGen { self.streamProcess = nil }
            }
            return code
        }.value
    }

    /// 仅脱离 Python 监听流，绝不终止已在独立会话运行中的 Unity 构建进程
    func detachStreamMonitorSync() {
        let proc = withLock { () -> Process? in
            generation &+= 1
            let p = streamProcess
            streamProcess = nil
            return p
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

// MARK: - 主状态管理（LocalBuildStore）

@MainActor
final class LocalBuildStore: ObservableObject {
    @Published var buildWorkspacePath: String = "" {
        didSet { UserDefaults.standard.set(buildWorkspacePath, forKey: "xyy.localBuild.buildWorkspacePath") }
    }
    @Published var sourceWorkspacePath: String = "" {
        didSet { UserDefaults.standard.set(sourceWorkspacePath, forKey: "xyy.localBuild.sourceWorkspacePath") }
    }
    @Published var buildScriptPath: String = "" {
        didSet { UserDefaults.standard.set(buildScriptPath, forKey: "xyy.localBuild.buildScriptPath") }
    }
    @Published var buildMode: LocalBuildMode = .incremental {
        didSet { UserDefaults.standard.set(buildMode.rawValue, forKey: "xyy.localBuild.buildMode") }
    }
    @Published var thermalProfile: LocalThermalProfile = .defaultProfile {
        didSet { UserDefaults.standard.set(thermalProfile.rawValue, forKey: "xyy.localBuild.thermalProfile") }
    }
    @Published var autoPublishLan: Bool = false {
        didSet { UserDefaults.standard.set(autoPublishLan, forKey: "xyy.localBuild.autoPublishLan") }
    }
    @Published var autoDeployToMacNative: Bool = false {
        didSet { UserDefaults.standard.set(autoDeployToMacNative, forKey: "xyy.localBuild.autoDeployToMacNative") }
    }
    @Published var keepLatestPlayers: Int = 2 {
        didSet {
            let clamped = min(max(keepLatestPlayers, 0), 20)
            UserDefaults.standard.set(clamped, forKey: "xyy.localBuild.keepLatestPlayers")
        }
    }
    @Published var extraBuildArgs: String = "" {
        didSet { UserDefaults.standard.set(extraBuildArgs, forKey: "xyy.localBuild.extraBuildArgs") }
    }

    @Published var status: LocalBuildStatusResult? = nil
    @Published var loadingStatus: Bool = false
    @Published var isStartingBuild: Bool = false
    @Published var isCleaning: Bool = false
    @Published var isSwitchingThermal: Bool = false

    @Published var streamLogs: [LauncherLogEntry] = []
    @Published var livePhase: String? = nil
    @Published var livePhaseLabel: String? = nil
    @Published var liveFraction: Double? = nil
    @Published var liveCurrentItem: String? = nil
    @Published var liveElapsedSec: Int? = nil

    @Published var noticeMessage: String? = nil
    @Published var noticeIsError: Bool = false

    var onBuildCompleted: ((LocalBuildSummary) -> Void)?

    private let bridge = LocalBuildBridge()
    private var pollTimer: Timer?
    private var pollActiveSharePath: String = ""
    private var isActivePage: Bool = false
    private var noticeTask: Task<Void, Never>?
    private var lastObservedRunning: Bool = false
    private static let maxStreamLogs = 300

    init() {
        let d = UserDefaults.standard
        if let v = d.string(forKey: "xyy.localBuild.buildWorkspacePath") { buildWorkspacePath = v }
        if let v = d.string(forKey: "xyy.localBuild.sourceWorkspacePath") { sourceWorkspacePath = v }
        if let v = d.string(forKey: "xyy.localBuild.buildScriptPath") { buildScriptPath = v }
        if let raw = d.string(forKey: "xyy.localBuild.buildMode"), let m = LocalBuildMode(rawValue: raw) {
            buildMode = m
        }
        if let raw = d.string(forKey: "xyy.localBuild.thermalProfile") {
            thermalProfile = LocalThermalProfile(normalizing: raw)
        }
        if d.object(forKey: "xyy.localBuild.autoPublishLan") != nil {
            autoPublishLan = d.bool(forKey: "xyy.localBuild.autoPublishLan")
        }
        if d.object(forKey: "xyy.localBuild.autoDeployToMacNative") != nil {
            autoDeployToMacNative = d.bool(forKey: "xyy.localBuild.autoDeployToMacNative")
        }
        if d.object(forKey: "xyy.localBuild.keepLatestPlayers") != nil {
            keepLatestPlayers = min(max(d.integer(forKey: "xyy.localBuild.keepLatestPlayers"), 0), 20)
        }
        if let v = d.string(forKey: "xyy.localBuild.extraBuildArgs") { extraBuildArgs = v }
    }

    var isBuilding: Bool {
        (status?.active_build.running ?? false) || isStartingBuild
    }

    var isExternalAttached: Bool {
        (status?.active_build.running ?? false) && (status?.active_build.external ?? false)
    }

    var effectiveThermalProfile: LocalThermalProfile {
        if isSwitchingThermal { return thermalProfile }
        if let running = status?.active_build.running, running,
           let det = status?.active_build.detected_thermal, !det.isEmpty {
            return LocalThermalProfile(normalizing: det)
        }
        return thermalProfile
    }

    var activePhaseEnum: LocalBuildPhase {
        let raw = livePhase ?? status?.active_build.phase ?? LocalBuildPhase.assetImport.rawValue
        return LocalBuildPhase(rawValue: raw) ?? .assetImport
    }

    var effectiveFraction: Double? {
        if let f = liveFraction { return min(max(f, 0), 1) }
        if let f = status?.active_build.fraction { return min(max(f, 0), 1) }
        return nil
    }

    var effectiveElapsedSec: Int {
        if let e = liveElapsedSec, isStartingBuild { return e }
        return status?.active_build.elapsed_sec ?? 0
    }

    var effectiveLogLines: [String] {
        if isStartingBuild && !streamLogs.isEmpty {
            return streamLogs.suffix(80).map(\.message)
        }
        return status?.active_build.log_tail ?? []
    }

    var previewPackageName: String {
        let cl = (status?.current_cl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        let ts = f.string(from: Date())
        return "XYY_Mac_CL\(cl.isEmpty ? "<cl>" : cl)_\(ts)"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func formatDuration(_ sec: Int) -> String {
        let s = max(0, sec)
        let h = s / 3600
        let m = (s % 3600) / 60
        let rem = s % 60
        return String(format: "%02d:%02d:%02d", h, m, rem)
    }

    static func formatLogAge(_ sec: Int) -> String {
        let s = max(0, sec)
        if s < 5 { return "刚刚更新" }
        if s < 60 { return "\(s) 秒前更新" }
        let m = s / 60
        if m < 60 { return "\(m) 分钟前更新" }
        return "\(m / 60) 小时前更新"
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

    func syncSourceWorkspace(from unityProjectPath: String) {
        var p = unityProjectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else {
            showNotice("设置中尚未配置 Unity 工程路径", isError: true)
            return
        }
        if p.hasSuffix("/client/unity") {
            p = String(p.dropLast("/client/unity".count))
        }
        sourceWorkspacePath = p
        showNotice("已从设置同步源码工作区：\(Theme.shortenPath(p, keep: 2))", isError: false)
    }

    // MARK: - Polling Lifecycle

    func setActivePage(_ active: Bool, shareAppPath: String = "") {
        isActivePage = active
        pollActiveSharePath = shareAppPath
        rescheduleTimer()
        if active && !buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Task { await refreshStatus(shareAppPath: shareAppPath, userTriggered: false) }
        }
    }

    func stopMonitorSync() {
        pollTimer?.invalidate()
        pollTimer = nil
        bridge.detachStreamMonitorSync()
    }

    private func rescheduleTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
        let ws = buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return }
        guard isActivePage || isBuilding else { return }

        let interval: TimeInterval = (isBuilding || isActivePage) ? 2.5 : 10.0
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.loadingStatus else { return }
                await self.refreshStatus(shareAppPath: self.pollActiveSharePath, userTriggered: false)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    // MARK: - Operations

    func refreshStatus(shareAppPath: String = "", userTriggered: Bool = false) async {
        pollActiveSharePath = shareAppPath
        let ws = buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else {
            status = nil
            if userTriggered {
                showNotice("请先选择 Mac 独立构建工作区目录", isError: true)
            }
            return
        }
        guard !loadingStatus else { return }
        loadingStatus = true
        defer { loadingStatus = false }

        var args = ["mac-build-status", "--build-workspace", ws, "--tail", "60", "--json"]
        let src = sourceWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !src.isEmpty { args.append(contentsOf: ["--source-workspace", src]) }
        let scr = buildScriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !scr.isEmpty { args.append(contentsOf: ["--script-path", scr]) }
        let shr = shareAppPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !shr.isEmpty { args.append(contentsOf: ["--share-app-path", shr]) }

        do {
            let res = try await bridge.runJSON(LocalBuildStatusResult.self, subcommandArgs: args)
            let wasRunning = lastObservedRunning
            self.status = res
            self.lastObservedRunning = res.active_build.running
            if !isSwitchingThermal, let det = res.active_build.detected_thermal, !det.isEmpty, res.active_build.running {
                let norm = LocalThermalProfile(normalizing: det)
                if thermalProfile != norm {
                    thermalProfile = norm
                }
            }
            if wasRunning && !res.active_build.running {
                livePhase = nil
                livePhaseLabel = nil
                liveFraction = nil
                liveCurrentItem = nil
                liveElapsedSec = nil
                if let summary = res.last_summary, summary.success, (autoPublishLan || autoDeployToMacNative) {
                    onBuildCompleted?(summary)
                }
            }
            rescheduleTimer()
            if userTriggered {
                if res.active_build.running {
                    let pidText = res.active_build.pid.map { "PID \($0)" } ?? "运行中"
                    showNotice("已刷新状态：构建进行中（\(pidText) · \(res.active_build.phase_label)）", isError: false)
                } else {
                    showNotice("已刷新本地构建与磁盘状态", isError: false)
                }
            }
        } catch {
            if userTriggered {
                showNotice("读取本地构建状态失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    func startBuild(modeOverride: LocalBuildMode? = nil, shareAppPath: String = "") async {
        let ws = buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else {
            showNotice("请先选择 Mac 独立构建工作区路径", isError: true)
            return
        }
        guard !isBuilding else {
            showNotice("当前已有构建运行中（PID \(status?.active_build.pid ?? 0)）", isError: true)
            return
        }

        let targetMode = modeOverride ?? buildMode
        buildMode = targetMode
        isStartingBuild = true
        streamLogs.removeAll()
        livePhase = LocalBuildPhase.assetImport.rawValue
        livePhaseLabel = LocalBuildPhase.assetImport.title
        liveFraction = 0.01
        liveCurrentItem = ""
        liveElapsedSec = 0
        rescheduleTimer()

        var args = [
            "mac-build-run",
            "--build-workspace", ws,
            "--mode", targetMode.rawValue,
            "--thermal", thermalProfile.rawValue,
            "--stream",
        ]
        let src = sourceWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !src.isEmpty { args.append(contentsOf: ["--source-workspace", src]) }
        let scr = buildScriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !scr.isEmpty { args.append(contentsOf: ["--script-path", scr]) }
        let extra = extraBuildArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        if !extra.isEmpty { args.append(contentsOf: ["--extra-args", extra]) }

        let code = await bridge.runBuildStream(subcommandArgs: args) { [weak self] line in
            Task { @MainActor [weak self] in
                self?.handleStreamLine(line)
            }
        }

        isStartingBuild = false
        await refreshStatus(shareAppPath: shareAppPath, userTriggered: false)
        if code != 0 && code != 130 && noticeMessage == nil {
            showNotice("构建进程退出异常（exit=\(code)）", isError: true)
        }
    }

    private func handleStreamLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let env = try? JSONDecoder().decode(LocalBuildStreamEnvelope.self, from: data) else {
            appendStreamLog(level: "RAW", message: line, ts: nil)
            return
        }
        switch env.event {
        case "log":
            appendStreamLog(level: env.level ?? "INFO", message: env.message ?? "", ts: env.ts)
        case "progress":
            if let p = env.phase { livePhase = p }
            if let pl = env.phase_label { livePhaseLabel = pl }
            if let f = env.fraction { liveFraction = f }
            if let cf = env.current_file { liveCurrentItem = cf }
            if let es = env.elapsed_sec { liveElapsedSec = es }
        case "result":
            let ok = env.success ?? false
            if ok {
                liveFraction = 1.0
                showNotice(env.message ?? "Mac 本地构建完成", isError: false)
                if (autoPublishLan || autoDeployToMacNative), let appPath = env.app_path, !appPath.isEmpty {
                    let summary = LocalBuildSummary(
                        success: true,
                        package_name: env.package_name ?? previewPackageName,
                        cl: env.cl,
                        build_timestamp: env.build_timestamp,
                        mode: buildMode.rawValue,
                        thermal: thermalProfile.rawValue,
                        duration_sec: env.elapsed_sec ?? 0,
                        finished_at: "",
                        app_path: appPath,
                        archive_path: env.archive_path,
                        size_bytes: 0,
                        log_path: nil,
                        error_message: nil
                    )
                    onBuildCompleted?(summary)
                }
            } else {
                showNotice(env.error ?? env.message ?? "Mac 本地构建失败", isError: true)
            }
        default:
            break
        }
    }

    private func appendStreamLog(level: String, message: String, ts: String?) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let stamp = ts ?? f.string(from: Date())
        streamLogs.append(LauncherLogEntry(level: level, message: message, ts: stamp))
        if streamLogs.count > Self.maxStreamLogs {
            streamLogs.removeFirst(streamLogs.count - Self.maxStreamLogs)
        }
    }

    /// 同步入口：点击瞬间立锁 isSwitchingThermal，彻底杜绝快速连点/异步竞态。
    func requestSwitchThermal(_ profile: LocalThermalProfile, shareAppPath: String = "") {
        guard !isSwitchingThermal else { return }
        guard profile != effectiveThermalProfile else { return }
        thermalProfile = profile
        guard status?.active_build.running == true || isStartingBuild else {
            showNotice("已设定默认构建档位：\(profile.label)", isError: false)
            return
        }
        let ws = buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return }

        isSwitchingThermal = true
        Task { [weak self] in
            await self?.performSwitchThermal(profile, workspace: ws, shareAppPath: shareAppPath)
        }
    }

    private func performSwitchThermal(_ profile: LocalThermalProfile, workspace ws: String, shareAppPath: String) async {
        defer { isSwitchingThermal = false }

        var args = ["mac-build-thermal", "--build-workspace", ws, "--thermal", profile.rawValue, "--json"]
        if let pid = status?.active_build.pid, pid > 0 {
            args.append(contentsOf: ["--pid", "\(pid)"])
        }
        do {
            let res = try await bridge.runJSON(LocalBuildThermalResult.self, subcommandArgs: args)
            showNotice(res.message ?? "已切换降噪档位为 \(profile.label)", isError: !res.success)
            // 等待可能并发中的旧轮询结束，确保切换后至少完成一次新鲜状态回读才解锁按钮
            var waited = 0
            while loadingStatus && waited < 60 {
                try? await Task.sleep(for: .milliseconds(80))
                waited += 1
            }
            await refreshStatus(shareAppPath: shareAppPath, userTriggered: false)
        } catch {
            showNotice("切换降噪档位失败：\(error.localizedDescription)", isError: true)
        }
    }

    func stopBuild(force: Bool = false, shareAppPath: String = "") async {
        let ws = buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return }
        var args = ["mac-build-stop", "--build-workspace", ws, "--json"]
        if let pid = status?.active_build.pid, pid > 0 {
            args.append(contentsOf: ["--pid", "\(pid)"])
        }
        if force { args.append("--force") }
        do {
            let res = try await bridge.runJSON(LauncherSimpleResult.self, subcommandArgs: args)
            showNotice(res.message ?? "已发送中止信号", isError: !res.success)
            bridge.detachStreamMonitorSync()
            isStartingBuild = false
            try? await Task.sleep(for: .seconds(0.5))
            await refreshStatus(shareAppPath: shareAppPath, userTriggered: false)
        } catch {
            showNotice("中止构建失败：\(error.localizedDescription)", isError: true)
        }
    }

    func cleanCache(
        category: LocalCleanupCategory,
        keepLatest: Int? = nil,
        shareAppPath: String = "",
        confirmLibrary: Bool = false
    ) async {
        let ws = buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else {
            showNotice("请先选择 Mac 独立构建工作区路径", isError: true)
            return
        }
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        var args = ["mac-build-clean", "--build-workspace", ws, "--category", category.rawValue, "--json"]
        if let kl = keepLatest {
            args.append(contentsOf: ["--keep-latest", "\(kl)"])
        } else if category == .oldPlayers {
            args.append(contentsOf: ["--keep-latest", "\(keepLatestPlayers)"])
        }
        let shr = shareAppPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !shr.isEmpty { args.append(contentsOf: ["--share-app-path", shr]) }
        if confirmLibrary { args.append("--confirm-library") }

        do {
            let res = try await bridge.runJSON(LocalBuildCleanResult.self, subcommandArgs: args)
            showNotice(res.message ?? "清理完成", isError: !res.success)
            await refreshStatus(shareAppPath: shareAppPath, userTriggered: false)
        } catch {
            showNotice("清理失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteArtifact(_ item: LocalBuildArtifact, shareAppPath: String = "") async {
        let ws = buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else {
            showNotice("请先选择 Mac 独立构建工作区路径", isError: true)
            return
        }
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        let targetPath = (item.package_dir?.isEmpty == false) ? item.package_dir! : item.path
        guard let jsonData = try? JSONEncoder().encode([targetPath]),
              let targetsJSON = String(data: jsonData, encoding: .utf8) else {
            showNotice("删除参数编码失败", isError: true)
            return
        }

        var args = ["mac-build-clean", "--build-workspace", ws, "--category", "old_players", "--targets", targetsJSON, "--json"]
        let shr = shareAppPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !shr.isEmpty { args.append(contentsOf: ["--share-app-path", shr]) }

        do {
            let res = try await bridge.runJSON(LocalBuildCleanResult.self, subcommandArgs: args)
            showNotice(res.message ?? "已删除 \(item.package_name)", isError: !res.success)
            await refreshStatus(shareAppPath: shareAppPath, userTriggered: false)
        } catch {
            showNotice("删除失败：\(error.localizedDescription)", isError: true)
        }
    }
}
