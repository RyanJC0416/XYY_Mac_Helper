import Foundation
import SwiftUI
import Combine
import AppKit
import Darwin

// MARK: - 打包版客户端数据模型（与 Resources/launcher/xyy_launcher.py 对齐）

struct LauncherLocalInfo: Codable, Equatable, Sendable {
    let repo_dir: String
    let exists: Bool
    let has_files: Bool?
    let is_svn: Bool
    let has_manifest: Bool?
    let revision: String
    let pending_revision: String?
    let pending_bytes: Int64?
    let cl: String?
    let app_version: String?
    let note: String?
    let url: String
    let exec_path: String
    let exec_exists: Bool
    let size_mb: Int
}

struct LauncherLocalBuildItem: Codable, Identifiable, Equatable, Sendable {
    var id: String { repo_dir }
    let dir_name: String
    let repo_dir: String
    let branch: String
    let revision: String
    let cl: String?
    let build_type: String?
    let note: String?
    let pipeline_note: String?
    let app_version: String?
    let build_time: String?
    let size_bytes: Int64
    let updated_at: String?
    let exec_path: String
    let exec_exists: Bool
    let has_manifest: Bool
    let is_active: Bool
    let running: Bool
    let running_pids: [Int]

    var isDev: Bool {
        (build_type ?? "").lowercased() == "development"
    }

    var isRelease: Bool {
        (build_type ?? "").lowercased() == "release"
    }

    var shortTitle: String {
        let b = branch.isEmpty ? dir_name : branch
        var s = revision.isEmpty ? b : "\(b) r\(revision)"
        if let c = cl, !c.isEmpty {
            s += " · CL\(c)"
        }
        return s
    }
}

struct LauncherStatusResult: Codable, Equatable, Sendable {
    let success: Bool
    let engine: String?
    let config_path: String
    let config_exists: Bool
    let remote_url: String
    let default_branch: String
    let exec_path: String
    let concurrency: Int?
    let svn_available: Bool
    let svn_bin: String
    let svn_version: String
    let crossover_installed: Bool
    let crossover_path: String?
    let crossover_version: String
    let wine_installed: Bool?
    let wine_path: String?
    let wine_bin: String?
    let wine_version: String?
    let d3dmetal_installed: Bool?
    let d3dmetal_path: String?
    let bottles: [String]
    let bottle_name: String
    let bottle_exists: Bool
    let storage_root: String
    let branch: String
    let local: LauncherLocalInfo
    let local_builds: [LauncherLocalBuildItem]?
    let running: Bool
    let running_pids: [Int]
    let player_log_path: String
}

struct LauncherBranchItem: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let path: String
    let remote_url: String
    var id: String { path }
}

struct LauncherBranchesResult: Codable, Sendable {
    let success: Bool
    let items: [LauncherBranchItem]
    let count: Int
}

struct LauncherRevisionItem: Codable, Identifiable, Hashable, Sendable {
    let revision: String
    let build_type: String?
    let changelist: String?
    let changelist_time: String?
    let tag: String?
    let author: String
    let date: String
    let message: String
    let total_bytes: Int64?
    let delta_bytes: Int64?
    var id: String { revision }

    var isDev: Bool {
        if let bt = build_type?.lowercased(), !bt.isEmpty {
            return bt == "development"
        }
        return message.lowercased().hasPrefix("w_dev")
    }

    var isRelease: Bool {
        if let bt = build_type?.lowercased(), !bt.isEmpty {
            return bt == "release"
        }
        return message.lowercased().hasPrefix("w_r_")
    }

    var isDaily: Bool {
        (tag ?? "").lowercased() == "daily"
    }
}

struct LauncherRevisionsResult: Codable, Sendable {
    let success: Bool
    let branch: String
    let latest_revision: String?
    let latest_by_type: [String: String]?
    let items: [LauncherRevisionItem]
    let count: Int
}

struct LauncherSimpleResult: Codable, Sendable {
    let success: Bool
    let message: String?
    let error: String?
    let killed: Int?
}

struct LauncherPlayerLogResult: Codable, Sendable {
    let success: Bool
    let path: String
    let content: String
}

// MARK: - Mac 原生 (.app) 内网分发与自建服务模型

enum LauncherPlatformMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case macLocalBuild = "mac_local_build"
    case macNative = "mac_native"
    case windowsWine = "windows_wine"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .macLocalBuild: return "Mac 本地构建"
        case .macNative: return "Mac 原生 (.app)"
        case .windowsWine: return "Windows (CrossOver/Wine)"
        }
    }
}

struct MacAppManifest: Codable, Equatable, Sendable {
    let schema: Int?
    let platform: String?
    let app_name: String
    let bundle_name: String?
    let bundle_id: String?
    let version: String
    let short_version: String?
    let bundle_version: String?
    let timestamp: String
    let package_name: String?
    let cl: String?
    let build_timestamp: String?
    let archive: String
    let archive_format: String?
    let size: Int64
    let sha256: String
    let executable: String?
    let note: String?

    var displayPackageTitle: String {
        if let pkg = package_name, !pkg.isEmpty { return pkg }
        if let c = cl, !c.isEmpty, let bt = build_timestamp, !bt.isEmpty {
            return "XYY_Mac_CL\(c)_\(bt)"
        }
        return "\(app_name) v\(version)"
    }
}

struct MacPullPreset: Codable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    var label: String
    var url: String
    var lastUsedAt: String?
    var packageName: String? = nil
    var cl: String? = nil
    var buildTimestamp: String? = nil

    var displayTitle: String {
        if let pkg = packageName, !pkg.isEmpty { return pkg }
        if let c = cl, !c.isEmpty, let bt = buildTimestamp, !bt.isEmpty {
            return "XYY_Mac_CL\(c)_\(bt)"
        }
        return label
    }

    var chronologicalSortKey: String {
        if let bt = buildTimestamp, !bt.isEmpty { return bt }
        if let lu = lastUsedAt, !lu.isEmpty { return "00000000_\(lu)" }
        return ""
    }
}

struct MacInspectResult: Codable, Equatable, Sendable {
    let success: Bool
    let resolved_url: String?
    let manifest_url: String?
    let archive_url: String?
    let manifest: MacAppManifest?
    let direct_archive: Bool?
    let error: String?
}

struct MacInstalledAppItem: Codable, Identifiable, Equatable, Sendable {
    var id: String { path }
    let path: String
    let slot_dir: String?
    let app_name: String
    let bundle_name: String?
    let bundle_id: String?
    let package_name: String
    let cl: String?
    let build_timestamp: String?
    let version: String
    let build_tag: String?
    let build_profile: String?
    let installed_at: String?
    let updated_at: String?
    let source_url: String?
    let source_kind: String?
    let size_bytes: Int64
    let running: Bool
    let running_pids: [Int]
    let manifest: MacAppManifest?

    var isLocalBuildSource: Bool {
        source_kind == "local_build" || source_url == "local_build"
    }

    var sourceKindLabel: String {
        switch source_kind {
        case "local_build": return "本地构建"
        case "lan_pull": return "局域网拉取"
        case "manual": return "本地已有"
        default:
            if source_url == "local_build" { return "本地构建" }
            if let s = source_url, s.lowercased().hasPrefix("http") { return "局域网拉取" }
            return "本地已有"
        }
    }

    var sourceKindColor: Color {
        switch sourceKindLabel {
        case "本地构建": return .purple
        case "局域网拉取": return .teal
        default: return .indigo
        }
    }

    var displayUpdatedAt: String {
        if let u = updated_at, !u.isEmpty { return u }
        if let raw = installed_at, !raw.isEmpty {
            return String(raw.prefix(16)).replacingOccurrences(of: "T", with: " ")
        }
        return "—"
    }
}

struct MacNativeStatusResult: Codable, Equatable, Sendable {
    let success: Bool
    let install_dir: String
    let installed_app_path: String
    let app_name: String?
    let installed: Bool
    let running: Bool
    let running_pids: [Int]
    let local_manifest: MacAppManifest?
    let installed_at: String?
    let source_url: String?
    let installed_apps: [MacInstalledAppItem]?
    let lan_ips: [String]
    let player_log_path: String?
}

enum LanNetworkUtil {
    static func detectLocalIPv4s() -> [String] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else {
            return []
        }
        defer { freeifaddrs(ifaddr) }

        var candidates: [(iface: String, ip: String)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = UInt32(current.pointee.ifa_flags)
            let isUp = (flags & UInt32(IFF_UP | IFF_RUNNING)) == UInt32(IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & UInt32(IFF_LOOPBACK)) != 0
            if isUp && !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let iface = String(cString: current.pointee.ifa_name)
                let virtualPrefixes = ["lo", "awdl", "llw", "anpi", "utun", "gif", "stf"]
                if virtualPrefixes.contains(where: { iface.hasPrefix($0) }) {
                    ptr = current.pointee.ifa_next
                    continue
                }
                var ipBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addrIn = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                if inet_ntop(AF_INET, &addrIn, &ipBuffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: ipBuffer)
                    if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") && ip != "0.0.0.0" {
                        candidates.append((iface: iface, ip: ip))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }

        func rank(_ iface: String) -> Int {
            if iface == "en0" { return 0 }
            if iface == "en1" { return 1 }
            if iface.hasPrefix("en") { return 2 }
            if iface.hasPrefix("bridge") { return 3 }
            return 4
        }

        candidates.sort { a, b in
            let ra = rank(a.iface)
            let rb = rank(b.iface)
            if ra != rb { return ra < rb }
            return a.iface < b.iface
        }

        var unique: [String] = []
        for item in candidates where !unique.contains(item.ip) {
            unique.append(item.ip)
        }
        return unique
    }

    static func normalizedHTTPURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    static func isValidHTTPURL(_ raw: String) -> Bool {
        let norm = normalizedHTTPURL(raw)
        guard !norm.isEmpty, let comps = URLComponents(string: norm),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return false
        }
        return true
    }
}

struct LauncherLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let level: String
    let message: String
    let ts: String

    var color: Color {
        switch level.uppercased() {
        case "OK": return .green
        case "WARN": return .orange
        case "FAIL", "ERROR": return .red
        case "RAW": return .secondary
        default: return .primary
        }
    }
}

private struct LauncherStreamEnvelope: Decodable {
    let event: String
    let ts: String?
    let level: String?
    let message: String?
    let success: Bool?
    let error: String?
    let stage: String?
    let done_files: Int?
    let total_files: Int?
    let item_unit: String?
    let done_bytes: Int64?
    let total_bytes: Int64?
    let fraction: Double?
    let speed_mb_s: Double?
    let eta_sec: Int?
    let current_file: String?
    let port: Int?
    let lan_ips: [String]?
    let urls: [String]?
    let manifest_url: String?
    let archive_url: String?
    let app_path: String?
    let version: String?
    let package_name: String?
    let cl: String?
    let build_timestamp: String?
    let manifest: MacAppManifest?
}

// MARK: - 进程桥接（JSON + 流式事件 + 中止）

final class LauncherBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var activeProcess: Process?

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    static func scriptPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("launcher/xyy_launcher.py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/Resources/launcher/xyy_launcher.py"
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
            throw NSError(domain: "XYYLauncher", code: 1, userInfo: [NSLocalizedDescriptionKey: "App 包内缺少 launcher/xyy_launcher.py"])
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
                if let simple = try? JSONDecoder().decode(LauncherSimpleResult.self, from: out),
                   let msg = simple.error ?? simple.message, !msg.isEmpty {
                    throw NSError(domain: "XYYLauncher", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
                let txt = String(data: err, encoding: .utf8) ?? String(data: out, encoding: .utf8) ?? "打包版命令执行失败"
                throw NSError(domain: "XYYLauncher", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: txt.trimmingCharacters(in: .whitespacesAndNewlines)])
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
            onLine(#"{"event":"result","success":false,"message":"App 包内缺少 launcher/xyy_launcher.py"}"#)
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
                onLine(#"{"event":"result","success":false,"message":"启动子进程失败"}"#)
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

// MARK: - 独立本机内网 HTTP 分发服务进程管理（与前景拉取任务解耦）

final class LanHostBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var generation: UInt64 = 0

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func start(
        appPath: String,
        port: Int,
        forceRepack: Bool,
        cl: String = "",
        buildTimestamp: String = "",
        packageName: String = "",
        onLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (Int32) -> Void
    ) {
        stop()
        guard let script = LauncherBridge.scriptPath() else {
            onLine(#"{"event":"result","success":false,"message":"App 包内缺少 launcher/xyy_launcher.py"}"#)
            onExit(1)
            return
        }

        let myGen: UInt64 = withLock {
            self.generation &+= 1
            return self.generation
        }

        var args = ["-u", script, "--workspace", "", "mac-serve", "--app-path", appPath, "--port", "\(port)", "--stream"]
        if forceRepack {
            args.append("--force-repack")
        }
        if !cl.isEmpty { args.append(contentsOf: ["--cl", cl]) }
        if !buildTimestamp.isEmpty { args.append(contentsOf: ["--build-timestamp", buildTimestamp]) }
        if !packageName.isEmpty { args.append(contentsOf: ["--package-name", packageName]) }

        let procEnv = P4Runtime.processEnvironment()
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let isCurrent: () -> Bool = { self.withLock { self.generation == myGen } }
            guard isCurrent() else { return }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv
            let inPipe = Pipe()
            let outPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = outPipe

            let registered = self.withLock { () -> Bool in
                guard self.generation == myGen else { return false }
                self.process = proc
                self.stdinPipe = inPipe
                return true
            }
            guard registered else { return }

            do {
                try proc.run()
            } catch {
                let stillCurrent = self.withLock { () -> Bool in
                    guard self.generation == myGen else { return false }
                    self.process = nil
                    self.stdinPipe = nil
                    return true
                }
                if stillCurrent {
                    onLine(#"{"event":"result","success":false,"message":"启动内网 HTTP 服务进程失败"}"#)
                    onExit(1)
                }
                return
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
            let stillCurrent = self.withLock { () -> Bool in
                guard self.generation == myGen else { return false }
                self.process = nil
                self.stdinPipe = nil
                return true
            }
            if stillCurrent {
                onExit(code)
            }
        }
    }

    func stop() {
        let (proc, pipe) = withLock { () -> (Process?, Pipe?) in
            generation &+= 1
            let p = process
            let inP = stdinPipe
            process = nil
            stdinPipe = nil
            return (p, inP)
        }
        if let pipe {
            if let data = "quit\n".data(using: .utf8) {
                try? pipe.fileHandleForWriting.write(contentsOf: data)
            }
            try? pipe.fileHandleForWriting.close()
        }
        if let proc, proc.isRunning {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if proc.isRunning { proc.terminate() }
            }
        }
    }

    func stopSync() {
        let (proc, pipe) = withLock { () -> (Process?, Pipe?) in
            generation &+= 1
            let p = process
            let inP = stdinPipe
            process = nil
            stdinPipe = nil
            return (p, inP)
        }
        if let pipe {
            if let data = "quit\n".data(using: .utf8) {
                try? pipe.fileHandleForWriting.write(contentsOf: data)
            }
            try? pipe.fileHandleForWriting.close()
        }
        if let proc, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(0.6)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }
}

// MARK: - 主状态管理（LauncherStore · 默认 Apple Silicon 最高性能档位）

@MainActor
final class LauncherStore: ObservableObject {
    @Published var status: LauncherStatusResult? = nil
    @Published var branches: [LauncherBranchItem] = []
    @Published var revisions: [LauncherRevisionItem] = []

    @Published var selectedBranch: String = "trunk"
    @Published var selectedRevision: String = ""
    @Published var storageRoot: String = "" {
        didSet { UserDefaults.standard.set(storageRoot, forKey: "xyy.launcher.storageRoot") }
    }
    @Published var autoCleanOtherBuilds: Bool = true {
        didSet { UserDefaults.standard.set(autoCleanOtherBuilds, forKey: "xyy.launcher.autoCleanOtherBuilds") }
    }

    // 运行引擎与路径（支持 CrossOver 与免费开源 Wine + Apple D3DMetal 双引擎）
    @Published var engineMode: String = "crossover" {
        didSet { UserDefaults.standard.set(engineMode, forKey: "xyy.launcher.engineMode") }
    }
    @Published var crossoverPath: String = "/Applications/CrossOver.app" {
        didSet { UserDefaults.standard.set(crossoverPath, forKey: "xyy.launcher.crossoverPath") }
    }
    @Published var winePath: String = "" {
        didSet { UserDefaults.standard.set(winePath, forKey: "xyy.launcher.winePath") }
    }

    // CrossOver 高性能默认档位（D3DMetal + MetalFX + MSync + Rosetta AVX2 + 1x 900p）
    @Published var bottleName: String = "XYY_Client" {
        didSet { UserDefaults.standard.set(bottleName, forKey: "xyy.launcher.bottleName") }
    }
    @Published var graphicsBackend: String = "d3dmetal" {
        didSet { UserDefaults.standard.set(graphicsBackend, forKey: "xyy.launcher.graphicsBackend") }
    }
    @Published var enableMSync: Bool = true {
        didSet { UserDefaults.standard.set(enableMSync, forKey: "xyy.launcher.enableMSync") }
    }
    @Published var enableMetalFX: Bool = true {
        didSet { UserDefaults.standard.set(enableMetalFX, forKey: "xyy.launcher.enableMetalFX") }
    }
    @Published var enableAVX: Bool = true {
        didSet { UserDefaults.standard.set(enableAVX, forKey: "xyy.launcher.enableAVX") }
    }
    @Published var enableMetalHud: Bool = false {
        didSet { UserDefaults.standard.set(enableMetalHud, forKey: "xyy.launcher.enableMetalHud") }
    }
    @Published var highResMode: Bool = false {
        didSet { UserDefaults.standard.set(highResMode, forKey: "xyy.launcher.highResMode") }
    }
    @Published var unityGfxApi: String = "auto" {
        didSet { UserDefaults.standard.set(unityGfxApi, forKey: "xyy.launcher.unityGfxApi") }
    }
    @Published var windowMode: String = "900p" {
        didSet { UserDefaults.standard.set(windowMode, forKey: "xyy.launcher.windowMode") }
    }
    @Published var extraArgs: String = "" {
        didSet { UserDefaults.standard.set(extraArgs, forKey: "xyy.launcher.extraArgs") }
    }

    // 平台模式切换与 Mac 原生 (.app) 局域网拉取 / 本机分发配置
    @Published var platformMode: LauncherPlatformMode = .windowsWine {
        didSet { UserDefaults.standard.set(platformMode.rawValue, forKey: "xyy.launcher.platformMode") }
    }
    @Published var macPullURL: String = "" {
        didSet { UserDefaults.standard.set(macPullURL, forKey: "xyy.launcher.macPullURL") }
    }
    @Published var macInstallDir: String = "" {
        didSet { UserDefaults.standard.set(macInstallDir, forKey: "xyy.launcher.macInstallDir") }
    }
    @Published var macShareAppPath: String = "" {
        didSet { UserDefaults.standard.set(macShareAppPath, forKey: "xyy.launcher.macShareAppPath") }
    }
    @Published var macHostPort: Int = 18080 {
        didSet {
            let clamped = min(max(macHostPort, 1024), 65535)
            UserDefaults.standard.set(clamped, forKey: "xyy.launcher.macHostPort")
        }
    }
    @Published var macExtraArgs: String = "" {
        didSet { UserDefaults.standard.set(macExtraArgs, forKey: "xyy.launcher.macExtraArgs") }
    }
    @Published var macDisplayMode: String = "default" {
        didSet { UserDefaults.standard.set(macDisplayMode, forKey: "xyy.launcher.macDisplayMode") }
    }
    @Published var macResolutionPreset: String = "default" {
        didSet { UserDefaults.standard.set(macResolutionPreset, forKey: "xyy.launcher.macResolutionPreset") }
    }

    @Published var macStatus: MacNativeStatusResult? = nil
    @Published var macRemoteManifest: MacAppManifest? = nil
    @Published var macRemoteInspectError: String? = nil
    @Published var macInspectingRemote: Bool = false
    @Published var macLoadingStatus: Bool = false
    @Published var macPullPresets: [MacPullPreset] = []

    @Published var detectedLanIPs: [String] = []
    @Published var lanHostRunning: Bool = false
    @Published var lanHostStarting: Bool = false
    @Published var lanHostPortActual: Int = 18080
    @Published var lanHostURLs: [String] = []
    @Published var lanHostArchiveURL: String = ""
    @Published var lanHostManifest: MacAppManifest? = nil
    @Published var lanHostError: String? = nil
    @Published var isDeployingLocalApp: Bool = false
    @Published var lastDeployedPackageName: String = ""
    @Published var selectedMacAppPath: String = "" {
        didSet { UserDefaults.standard.set(selectedMacAppPath, forKey: "xyy.launcher.selectedMacAppPath") }
    }

    @Published var loadingStatus: Bool = false
    @Published var loadingRevisions: Bool = false
    @Published var isRunningTask: Bool = false
    @Published var currentTaskTitle: String = ""
    @Published var lastSuccess: Bool? = nil
    @Published var lastMessage: String? = nil

    // 实时同步进度条状态
    @Published var progressStage: String = ""
    @Published var progressFraction: Double? = nil
    @Published var progressDoneFiles: Int = 0
    @Published var progressTotalFiles: Int = 0
    @Published var progressItemUnit: String = "文件"
    @Published var progressDoneBytes: Int64 = 0
    @Published var progressTotalBytes: Int64 = 0
    @Published var progressSpeedMBs: Double = 0
    @Published var progressEtaSec: Int = -1
    @Published var progressCurrentFile: String = ""

    @Published var logs: [LauncherLogEntry] = []
    @Published var showLogDrawer: Bool = false
    @Published var playerLogContent: String = ""
    @Published var playerLogPath: String = ""

    @Published var noticeMessage: String? = nil
    @Published var noticeIsError: Bool = false

    let localBuild = LocalBuildStore()
    private var localBuildCancellable: AnyCancellable?
    private let bridge = LauncherBridge()
    private let lanHostBridge = LanHostBridge()
    private var noticeTask: Task<Void, Never>?
    private static let maxLogs = 600

    private static var macPresetsFileURL: URL {
        AppPaths.supportDir
            .appendingPathComponent("launcher", isDirectory: true)
            .appendingPathComponent("mac_presets.json")
    }

    init() {
        let d = UserDefaults.standard
        if let v = d.string(forKey: "xyy.launcher.storageRoot") { storageRoot = v }
        if d.object(forKey: "xyy.launcher.autoCleanOtherBuilds") != nil {
            autoCleanOtherBuilds = d.bool(forKey: "xyy.launcher.autoCleanOtherBuilds")
        }
        if let v = d.string(forKey: "xyy.launcher.engineMode"), (v == "crossover" || v == "wine") { engineMode = v }
        if let v = d.string(forKey: "xyy.launcher.crossoverPath"), !v.isEmpty { crossoverPath = v }
        if let v = d.string(forKey: "xyy.launcher.winePath") { winePath = v }
        if let v = d.string(forKey: "xyy.launcher.bottleName"), !v.isEmpty { bottleName = v }
        if let v = d.string(forKey: "xyy.launcher.graphicsBackend"), !v.isEmpty { graphicsBackend = v }
        if d.object(forKey: "xyy.launcher.enableMSync") != nil { enableMSync = d.bool(forKey: "xyy.launcher.enableMSync") }
        if d.object(forKey: "xyy.launcher.enableMetalFX") != nil { enableMetalFX = d.bool(forKey: "xyy.launcher.enableMetalFX") }
        if d.object(forKey: "xyy.launcher.enableAVX") != nil { enableAVX = d.bool(forKey: "xyy.launcher.enableAVX") }
        if d.object(forKey: "xyy.launcher.enableMetalHud") != nil { enableMetalHud = d.bool(forKey: "xyy.launcher.enableMetalHud") }
        if d.object(forKey: "xyy.launcher.highResMode") != nil { highResMode = d.bool(forKey: "xyy.launcher.highResMode") }
        if let v = d.string(forKey: "xyy.launcher.unityGfxApi"), !v.isEmpty { unityGfxApi = v }
        if let v = d.string(forKey: "xyy.launcher.windowMode"), !v.isEmpty { windowMode = v }
        if let v = d.string(forKey: "xyy.launcher.extraArgs") { extraArgs = v }

        if let rawMode = d.string(forKey: "xyy.launcher.platformMode"),
           let mode = LauncherPlatformMode(rawValue: rawMode) {
            platformMode = mode
        }
        if let v = d.string(forKey: "xyy.launcher.macPullURL") { macPullURL = v }
        if let v = d.string(forKey: "xyy.launcher.macInstallDir") { macInstallDir = v }
        if let v = d.string(forKey: "xyy.launcher.macShareAppPath") { macShareAppPath = v }
        if d.object(forKey: "xyy.launcher.macHostPort") != nil {
            let p = d.integer(forKey: "xyy.launcher.macHostPort")
            if p >= 1024 && p <= 65535 { macHostPort = p }
        }
        if let v = d.string(forKey: "xyy.launcher.macExtraArgs") { macExtraArgs = v }
        if let v = d.string(forKey: "xyy.launcher.macDisplayMode") { macDisplayMode = v }
        if let v = d.string(forKey: "xyy.launcher.macResolutionPreset") { macResolutionPreset = v }
        if let v = d.string(forKey: "xyy.launcher.selectedMacAppPath") { selectedMacAppPath = v }

        loadMacPresets()
        detectedLanIPs = LanNetworkUtil.detectLocalIPv4s()
        // 转发嵌套 localBuild 变更，确保顶部状态栏与主卡片同步刷新
        localBuildCancellable = localBuild.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        localBuild.onBuildCompleted = { [weak self] summary in
            guard let self, let appPath = summary.app_path, !appPath.isEmpty else { return }
            if self.localBuild.autoDeployToMacNative {
                Task { @MainActor [weak self] in
                    await self?.deployLocalBuildToMacInstallDir(
                        appPath: appPath,
                        cl: summary.cl ?? "",
                        buildTimestamp: summary.build_timestamp ?? "",
                        packageName: summary.package_name
                    )
                }
            }
            if self.localBuild.autoPublishLan {
                self.publishLocalBuildToLanHost(
                    appPath: appPath,
                    cl: summary.cl ?? "",
                    buildTimestamp: summary.build_timestamp ?? "",
                    packageName: summary.package_name
                )
            }
        }
    }

    var isGameRunning: Bool { status?.running ?? false }
    var isInstalled: Bool { status?.local.exec_exists ?? false }
    var localWinBuilds: [LauncherLocalBuildItem] { status?.local_builds ?? [] }
    var installedMacApps: [MacInstalledAppItem] { macStatus?.installed_apps ?? [] }
    var selectedMacApp: MacInstalledAppItem? {
        let apps = installedMacApps
        if !selectedMacAppPath.isEmpty, let matched = apps.first(where: { $0.path == selectedMacAppPath }) {
            return matched
        }
        return apps.first
    }
    var isMacAppInstalled: Bool { !installedMacApps.isEmpty || (macStatus?.installed ?? false) }
    var isMacAppRunning: Bool { selectedMacApp?.running ?? (macStatus?.running ?? false) }
    var normalizedMacPullURL: String { LanNetworkUtil.normalizedHTTPURL(macPullURL) }
    var isMacPullURLValid: Bool { LanNetworkUtil.isValidHTTPURL(macPullURL) }
    var isMacUpToDate: Bool {
        guard isMacAppInstalled,
              let remoteSha = macRemoteManifest?.sha256.lowercased(), !remoteSha.isEmpty,
              let localSha = macStatus?.local_manifest?.sha256.lowercased(), !localSha.isEmpty else {
            return false
        }
        return remoteSha == localSha
    }
    var effectiveMacInstallDir: String {
        let p = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.isEmpty {
            return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Games/XYY_Mac_Builds").path
        }
        return p
    }
    var displayMacInstallDir: String {
        let p = effectiveMacInstallDir
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if p.hasPrefix(home) { return "~" + p.dropFirst(home.count) }
        return p
    }
    var isWineMode: Bool { engineMode == "wine" }
    var isActiveEngineReady: Bool {
        guard let st = status else { return false }
        return isWineMode ? (st.wine_installed == true) : st.crossover_installed
    }
    var activeEngineLabel: String {
        guard let st = status else { return isWineMode ? "Wine + D3DMetal" : "CrossOver" }
        if isWineMode {
            if st.wine_installed == true {
                return st.d3dmetal_installed == true ? "Wine + D3DMetal" : "开源 Wine（缺 D3DMetal）"
            }
            return "未安装开源 Wine"
        }
        return st.crossover_installed ? "CrossOver \(st.crossover_version)" : "未安装 CrossOver"
    }
    var hasLocalFiles: Bool {
        (status?.local.has_files ?? false)
            || isInstalled
            || (status?.local.pending_bytes ?? 0) > 0
            || (status?.local.has_manifest ?? false)
    }
    var currentLocalRevision: String { status?.local.revision ?? "" }

    /// 供未安装 CrossOver 的用户一键复制给本机 AI Agent 自动部署免费 Wine + Apple D3DMetal (GPTK)
    var wineAgentInstallPrompt: String {
        let currentWine = winePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetWineHint = currentWine.isEmpty ? "/Applications/Wine Crossover.app" : currentWine
        return """
        请帮我在这台 Apple Silicon Mac 上免费部署「开源 Wine + Apple 官方免费 D3DMetal (Game Porting Toolkit)」，作为 XYY_Mac_Helper 打包版的运行引擎（替代收费 CrossOver）。请按以下 4 步自动执行并在需要我手动下载苹果官网 DMG 时暂停提示我：

        ### 第 1 步：检查 Rosetta 2 与 Homebrew
        1. 若未安装 Rosetta 2，执行：`softwareupdate --install-rosetta --agree-to-license`
        2. 检查 `brew --version`，若未安装 Homebrew 请引导我安装。

        ### 第 2 步：安装免费开源 Wine-CrossOver（LGPL，自带 MSync）
        执行以下命令安装社区维护的开源 Wine-CrossOver 到 `/Applications/Wine Crossover.app`：
        ```bash
        brew tap gcenx/wine
        brew install --cask --no-quarantine gcenx/wine/wine-crossover
        ```
        确认二进制存在：`ls -la "/Applications/Wine Crossover.app/Contents/SharedSupport/wine/bin/wine"`

        ### 第 3 步：集成 Apple 官方免费 D3DMetal（Game Porting Toolkit）
        1. 先检查我本机 `~/Downloads` 或 `/Volumes` 是否已有 Apple 的 `Game_Porting_Toolkit*.dmg` / `Evaluation environment for Windows games*`。
        2. 如果没有，请暂停并引导我打开苹果开发者下载页免费登录下载最新 **Game Porting Toolkit** DMG：
           `https://developer.apple.com/download/all/?q=Game%20Porting%20Toolkit`
        3. 下载并双击挂载该 DMG 后，将里面的 `redist/lib`（包含 `external/D3DMetal.framework`、`libd3dshared.dylib` 和 `wine/x86_64-windows/*.dll`）通过 `ditto` 拷入 Wine 或 Helper 专用目录（二选一，推荐方式 A）：
           - **方式 A（推荐，直接写入 Wine Crossover.app）**：
             ```bash
             VOL=$(ls -d /Volumes/Evaluation* 2>/dev/null | head -n 1)
             ditto "$VOL/redist/lib" "/Applications/Wine Crossover.app/Contents/SharedSupport/wine/lib"
             ```
           - **方式 B（不改 .app，写入 Helper 独立目录）**：
             ```bash
             VOL=$(ls -d /Volumes/Evaluation* 2>/dev/null | head -n 1)
             mkdir -p "$HOME/Library/Application Support/XYY_Mac_Helper/launcher/gptk"
             ditto "$VOL/redist/lib" "$HOME/Library/Application Support/XYY_Mac_Helper/launcher/gptk/lib"
             ```

        ### 第 4 步：自动写入 XYY_Mac_Helper 配置并复检
        执行以下命令把 Helper 切到免费 Wine + D3DMetal 模式并验收：
        ```bash
        defaults write local.tools.xyy-mac-helper xyy.launcher.engineMode -string "wine"
        defaults write local.tools.xyy-mac-helper xyy.launcher.winePath -string "\(targetWineHint)"
        defaults write local.tools.xyy-mac-helper xyy.launcher.windowMode -string "fullscreen"
        python3 /Applications/XYY_Mac_Helper.app/Contents/Resources/launcher/xyy_launcher.py status --engine wine --wine-path "\(targetWineHint)" --json
        ```
        请确认输出中 `wine_installed: true` 且 `d3dmetal_installed: true`，然后告诉我回到 XYY_Mac_Helper 点击「我已装好，立即复检」即可直接启动打包版。
        """
    }

    var perfPresetSummary: String {
        var parts = [isWineMode ? (status?.d3dmetal_installed == true ? "D3DMetal(GPTK)" : "Wine") : graphicsBackend.uppercased()]
        if (isWineMode || graphicsBackend == "d3dmetal") && enableMetalFX { parts.append("MetalFX") }
        if enableMSync { parts.append("MSync") }
        if enableAVX { parts.append("AVX2") }
        parts.append(highResMode ? "Retina" : "1x")
        return parts.joined(separator: " · ")
    }

    var progressDetailText: String {
        var parts: [String] = []
        if let frac = progressFraction, frac >= 0 {
            parts.append(String(format: "%.1f%%", min(max(frac, 0), 1) * 100.0))
        }
        if progressTotalBytes > 0 {
            parts.append("\(Self.formatBytes(progressDoneBytes)) / \(Self.formatBytes(progressTotalBytes))")
        } else if progressDoneBytes > 0 {
            parts.append("已同步 \(Self.formatBytes(progressDoneBytes))")
        }
        let unit = progressItemUnit.isEmpty ? "文件" : progressItemUnit
        if progressTotalFiles > 0 {
            parts.append("\(progressDoneFiles) / \(progressTotalFiles) \(unit)")
        } else if progressDoneFiles > 0 {
            parts.append("\(progressDoneFiles) \(unit)")
        }
        if progressSpeedMBs > 0.05 {
            parts.append(String(format: "%.1f MB/s", progressSpeedMBs))
        }
        if progressEtaSec > 0 {
            let m = progressEtaSec / 60
            let s = progressEtaSec % 60
            parts.append(m > 0 ? "约剩 \(m)m\(s)s" : "约剩 \(s)s")
        }
        return parts.isEmpty ? "正在连接分发服务并计算差异…" : parts.joined(separator: " · ")
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 1.0 { return String(format: "%.2f GB", gb) }
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.1f MB", mb)
    }

    private func resetProgress() {
        progressStage = ""
        progressFraction = nil
        progressDoneFiles = 0
        progressTotalFiles = 0
        progressItemUnit = "文件"
        progressDoneBytes = 0
        progressTotalBytes = 0
        progressSpeedMBs = 0
        progressEtaSec = -1
        progressCurrentFile = ""
    }

    func applyBestPerformancePreset() {
        graphicsBackend = "d3dmetal"
        enableMSync = true
        enableMetalFX = true
        enableAVX = true
        highResMode = false
        windowMode = "900p"
        unityGfxApi = "auto"
        showNotice("已恢复 Apple Silicon 最高性能推荐档位（D3DMetal + MetalFX + MSync + AVX2 + 16:9 900p）", isError: false)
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

    func appendLog(level: String, message: String, ts: String? = nil) {
        logs.append(LauncherLogEntry(level: level, message: message, ts: ts ?? Self.nowString()))
        if logs.count > Self.maxLogs {
            logs.removeFirst(logs.count - Self.maxLogs)
        }
    }

    func clearLogs() {
        logs.removeAll()
        lastSuccess = nil
        lastMessage = nil
    }

    func cancelActiveTask() {
        bridge.cancelActive()
        appendLog(level: "WARN", message: "已中止当前任务（已落盘的文件保留，下次拉取将自动校验复用续传）")
    }

    // MARK: - Refresh / Branches / Revisions

    func refreshStatus(workspace: String, alsoFetchRemote: Bool = false, userTriggered: Bool = false) async {
        guard !workspace.isEmpty else { return }
        loadingStatus = true
        defer { loadingStatus = false }
        var args = ["status", "--json", "--branch", selectedBranch, "--bottle", bottleName, "--engine", engineMode]
        if !crossoverPath.isEmpty { args.append(contentsOf: ["--crossover-path", crossoverPath]) }
        if !winePath.isEmpty { args.append(contentsOf: ["--wine-path", winePath]) }
        if !storageRoot.isEmpty {
            args.append(contentsOf: ["--storage-root", storageRoot])
        }
        do {
            let st = try await bridge.runJSON(LauncherStatusResult.self, workspace: workspace, subcommandArgs: args)
            self.status = st
            if self.storageRoot.isEmpty && !st.storage_root.isEmpty {
                self.storageRoot = st.storage_root
            }
            if !st.branch.isEmpty && selectedBranch.isEmpty {
                self.selectedBranch = st.branch
            }
            if alsoFetchRemote && st.config_exists {
                await fetchBranches(workspace: workspace)
                await fetchRevisions(workspace: workspace, notifySuccess: userTriggered)
            }
        } catch {
            showNotice("读取打包版状态失败：\(error.localizedDescription)", isError: true)
        }
    }

    func fetchBranches(workspace: String) async {
        guard !workspace.isEmpty else { return }
        do {
            let res = try await bridge.runJSON(LauncherBranchesResult.self, workspace: workspace, subcommandArgs: ["branches", "--json"])
            self.branches = res.items
            if !res.items.contains(where: { $0.path == selectedBranch }), let first = res.items.first {
                selectedBranch = first.path
            }
        } catch {
            showNotice("读取分支列表失败：\(error.localizedDescription)", isError: true)
        }
    }

    func fetchRevisions(workspace: String, notifySuccess: Bool = false) async {
        guard !workspace.isEmpty else { return }
        loadingRevisions = true
        defer { loadingRevisions = false }
        let prevTop = self.revisions.first?.revision ?? ""
        do {
            let res = try await bridge.runJSON(
                LauncherRevisionsResult.self,
                workspace: workspace,
                subcommandArgs: ["revisions", "--branch", selectedBranch, "--limit", "80", "--json"]
            )
            self.revisions = res.items
            let newTop = res.items.first?.revision ?? res.latest_revision ?? ""
            if selectedRevision.isEmpty
                || !res.items.contains(where: { $0.revision == selectedRevision })
                || (selectedRevision == prevTop && !newTop.isEmpty)
            {
                selectedRevision = newTop
            }
            if notifySuccess {
                let latestText = newTop.isEmpty ? "无记录" : "最新 r\(newTop)"
                showNotice("已刷新版本列表：\(latestText)（共 \(res.items.count) 个版本）", isError: false)
            }
        } catch {
            showNotice("拉取打包版本列表失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Sync / Launch / Kill / Player.log

    func syncBuild(workspace: String, revision: String, fix: Bool) async {
        guard !isRunningTask else {
            showNotice("已有任务正在执行（\(currentTaskTitle)）", isError: true)
            return
        }
        var args = ["sync", "--branch", selectedBranch, "--stream"]
        if !storageRoot.isEmpty { args.append(contentsOf: ["--storage-root", storageRoot]) }
        if !revision.isEmpty { args.append(contentsOf: ["--revision", revision]) }
        if fix {
            args.append("--fix")
        } else {
            args.append(autoCleanOtherBuilds ? "--clean-others" : "--no-clean-others")
        }
        let title = fix
            ? "校验并按需修复 \(selectedBranch)"
            : "拉取更新 \(selectedBranch)\(revision.isEmpty ? "（最新）" : " r\(revision)")"
        let ok = await runStreamingTask(workspace: workspace, title: title, args: args)
        if ok {
            await refreshStatus(workspace: workspace, alsoFetchRemote: false)
        }
    }

    func switchToLocalWinBuild(_ item: LauncherLocalBuildItem, workspace: String) async {
        let targetBranch: String = {
            let b = item.branch.trimmingCharacters(in: .whitespacesAndNewlines)
            if let exact = branches.first(where: { $0.path == b || $0.name == b }) {
                return exact.path
            }
            if let suffixed = branches.first(where: { $0.path.hasSuffix("/\(b)") || $0.path.replacingOccurrences(of: "/", with: "_") == b }) {
                return suffixed.path
            }
            return b.isEmpty ? selectedBranch : b
        }()
        if targetBranch != selectedBranch {
            selectedBranch = targetBranch
        }
        await refreshStatus(workspace: workspace, alsoFetchRemote: false)
        await fetchRevisions(workspace: workspace)
        showNotice("已切换到本地分支 \(item.shortTitle)", isError: false)
    }

    func launchGame(workspace: String, repoDir: String? = nil, labelOverride: String? = nil) async {
        guard !isRunningTask else {
            showNotice("已有任务正在执行（\(currentTaskTitle)）", isError: true)
            return
        }
        var args = [
            "launch",
            "--branch", selectedBranch,
            "--engine", engineMode,
            "--bottle", bottleName,
            "--backend", graphicsBackend,
            enableMSync ? "--msync" : "--no-msync",
            enableMetalFX ? "--metalfx" : "--no-metalfx",
            enableAVX ? "--avx" : "--no-avx",
            "--unity-gfx", unityGfxApi,
            "--window-mode", windowMode,
            "--stream",
        ]
        if let rd = repoDir, !rd.isEmpty { args.append(contentsOf: ["--repo-dir", rd]) }
        if !crossoverPath.isEmpty { args.append(contentsOf: ["--crossover-path", crossoverPath]) }
        if !winePath.isEmpty { args.append(contentsOf: ["--wine-path", winePath]) }
        if !storageRoot.isEmpty { args.append(contentsOf: ["--storage-root", storageRoot]) }
        if enableMetalHud { args.append("--metal-hud") }
        if highResMode { args.append("--high-res") }
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let scale = highResMode ? screen.backingScaleFactor : 1.0
            let maxW = max(640, Int(screen.visibleFrame.width * scale))
            let maxH = max(360, Int((screen.visibleFrame.height - 32.0) * scale))
            args.append(contentsOf: ["--max-width", "\(maxW)", "--max-height", "\(maxH)"])
        }
        if !extraArgs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args.append(contentsOf: ["--extra-args", extraArgs.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        let engineTag = isWineMode ? "开源 Wine" : "CrossOver (\(graphicsBackend.uppercased()))"
        let suffix = (labelOverride?.isEmpty == false) ? "（\(labelOverride!)）" : ""
        let ok = await runStreamingTask(workspace: workspace, title: "通过 \(engineTag) 启动打包版\(suffix)", args: args)
        if ok {
            try? await Task.sleep(for: .seconds(1.5))
            await refreshStatus(workspace: workspace, alsoFetchRemote: false)
        }
    }

    func purgeBuild(workspace: String, targetRepoDir: String? = nil, targetLabel: String? = nil) async {
        guard !isRunningTask else {
            showNotice("已有任务正在执行（\(currentTaskTitle)）", isError: true)
            return
        }
        let label = (targetLabel?.isEmpty == false) ? targetLabel! : selectedBranch
        isRunningTask = true
        currentTaskTitle = "清空本地打包目录 \(label)"
        appendLog(level: "INFO", message: "▶ 正在清空 \(label) 本地打包文件并释放空间…")
        defer {
            isRunningTask = false
            currentTaskTitle = ""
        }
        var args = ["purge", "--branch", selectedBranch, "--json"]
        if !storageRoot.isEmpty { args.append(contentsOf: ["--storage-root", storageRoot]) }
        if let rd = targetRepoDir, !rd.isEmpty { args.append(contentsOf: ["--repo-dir", rd]) }
        do {
            let res = try await bridge.runJSON(LauncherSimpleResult.self, workspace: workspace, subcommandArgs: args)
            let msg = res.message ?? "已清空本地打包目录"
            lastSuccess = res.success
            lastMessage = msg
            appendLog(level: res.success ? "OK" : "FAIL", message: msg)
            showNotice(msg, isError: !res.success)
            await refreshStatus(workspace: workspace, alsoFetchRemote: false)
        } catch {
            let msg = "清空失败：\(error.localizedDescription)"
            lastSuccess = false
            lastMessage = msg
            appendLog(level: "FAIL", message: msg)
            showNotice(msg, isError: true)
        }
    }

    func killGame(workspace: String) async {
        do {
            let res = try await bridge.runJSON(LauncherSimpleResult.self, workspace: workspace, subcommandArgs: ["kill", "--json"])
            showNotice(res.message ?? "已终止打包版进程", isError: !res.success)
            appendLog(level: "WARN", message: res.message ?? "已终止打包版进程")
            await refreshStatus(workspace: workspace, alsoFetchRemote: false)
        } catch {
            showNotice("终止失败：\(error.localizedDescription)", isError: true)
        }
    }

    func loadPlayerLog(workspace: String) async {
        do {
            let res = try await bridge.runJSON(
                LauncherPlayerLogResult.self,
                workspace: workspace,
                subcommandArgs: ["player-log", "--bottle", bottleName, "--engine", engineMode, "--tail", "150", "--json"]
            )
            self.playerLogPath = res.path
            self.playerLogContent = res.content
        } catch {
            self.playerLogContent = "读取 Player.log 失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Streaming Core

    private func runStreamingTask(workspace: String, title: String, args: [String]) async -> Bool {
        isRunningTask = true
        showLogDrawer = true
        currentTaskTitle = title
        lastSuccess = nil
        lastMessage = nil
        resetProgress()
        progressStage = title
        appendLog(level: "INFO", message: "▶ \(title)")

        let code = await bridge.runStream(workspace: workspace, subcommandArgs: args) { [weak self] line in
            Task { @MainActor [weak self] in
                self?.handleStreamLine(line)
            }
        }

        if isRunningTask {
            isRunningTask = false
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
              let env = try? JSONDecoder().decode(LauncherStreamEnvelope.self, from: data) else {
            appendLog(level: "RAW", message: line)
            return
        }
        switch env.event {
        case "log":
            appendLog(level: env.level ?? "INFO", message: env.message ?? "", ts: env.ts)
        case "progress":
            if let st = env.stage, !st.isEmpty { progressStage = st }
            if let frac = env.fraction {
                progressFraction = frac >= 0 ? min(max(frac, 0), 1) : nil
            }
            if let df = env.done_files { progressDoneFiles = df }
            if let tf = env.total_files { progressTotalFiles = tf }
            if let unit = env.item_unit, !unit.isEmpty { progressItemUnit = unit }
            if let db = env.done_bytes { progressDoneBytes = db }
            if let tb = env.total_bytes { progressTotalBytes = tb }
            if let sp = env.speed_mb_s { progressSpeedMBs = sp }
            if let eta = env.eta_sec { progressEtaSec = eta }
            if let cf = env.current_file { progressCurrentFile = cf }
        case "result":
            isRunningTask = false
            currentTaskTitle = ""
            let ok = env.success ?? false
            lastSuccess = ok
            if ok { progressFraction = 1.0 }
            let msg = env.error ?? env.message ?? (ok ? "执行完成" : "执行失败")
            lastMessage = msg
            showNotice(msg, isError: !ok)
        default:
            break
        }
    }

    private static func nowString() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    // MARK: - Mac 原生 (.app) 预设持久化与状态刷新

    private func loadMacPresets() {
        let url = Self.macPresetsFileURL
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([MacPullPreset].self, from: data) else {
            return
        }
        macPullPresets = Self.sortMacPresetsChronologically(items)
    }

    private static func sortMacPresetsChronologically(_ items: [MacPullPreset]) -> [MacPullPreset] {
        items.sorted { a, b in
            let ka = a.chronologicalSortKey
            let kb = b.chronologicalSortKey
            if ka != kb { return ka > kb }
            return a.displayTitle > b.displayTitle
        }
    }

    private func saveMacPresets() {
        let url = Self.macPresetsFileURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(macPullPresets) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func saveCurrentMacPreset(label: String? = nil) {
        let norm = normalizedMacPullURL
        guard LanNetworkUtil.isValidHTTPURL(norm) else {
            showNotice("当前拉取 URL 无效，无法保存预设", isError: true)
            return
        }
        upsertMacPreset(url: norm, label: label)
        showNotice("已保存拉取地址到本机预设列表", isError: false)
    }

    private func upsertMacPreset(
        url: String,
        label: String? = nil,
        manifest: MacAppManifest? = nil
    ) {
        let norm = LanNetworkUtil.normalizedHTTPURL(url)
        guard !norm.isEmpty else { return }
        let defaultLabel: String = {
            if let l = label?.trimmingCharacters(in: .whitespacesAndNewlines), !l.isEmpty { return l }
            if let m = manifest { return m.displayPackageTitle }
            if let comps = URLComponents(string: norm), let host = comps.host {
                return comps.port.map { "\(host):\($0)" } ?? host
            }
            return norm
        }()
        let ts = Self.nowString()
        macPullPresets.removeAll { LanNetworkUtil.normalizedHTTPURL($0.url) == norm }
        macPullPresets.insert(
            MacPullPreset(
                id: UUID().uuidString,
                label: defaultLabel,
                url: norm,
                lastUsedAt: ts,
                packageName: manifest?.package_name,
                cl: manifest?.cl,
                buildTimestamp: manifest?.build_timestamp
            ),
            at: 0
        )
        macPullPresets = Self.sortMacPresetsChronologically(macPullPresets)
        if macPullPresets.count > 20 {
            macPullPresets = Array(macPullPresets.prefix(20))
        }
        saveMacPresets()
    }

    func removeMacPreset(id: String) {
        macPullPresets.removeAll { $0.id == id }
        saveMacPresets()
    }

    func clearMacPresets() {
        macPullPresets.removeAll()
        saveMacPresets()
        showNotice("已清空本机拉取地址历史", isError: false)
    }

    func refreshDetectedLanIPs() {
        let swiftIPs = LanNetworkUtil.detectLocalIPv4s()
        if !swiftIPs.isEmpty {
            detectedLanIPs = swiftIPs
        }
    }

    func refreshMacStatus(alsoInspectRemote: Bool = false, userTriggered: Bool = false) async {
        macLoadingStatus = true
        defer { macLoadingStatus = false }
        refreshDetectedLanIPs()
        var args = ["mac-status", "--json"]
        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty {
            args.append(contentsOf: ["--install-dir", dir])
        }
        do {
            let st = try await bridge.runJSON(MacNativeStatusResult.self, workspace: "", subcommandArgs: args)
            self.macStatus = st
            if self.macInstallDir.isEmpty && !st.install_dir.isEmpty {
                self.macInstallDir = st.install_dir
            }
            let apps = st.installed_apps ?? []
            if let first = apps.first {
                if self.selectedMacAppPath.isEmpty || !apps.contains(where: { $0.path == self.selectedMacAppPath }) {
                    self.selectedMacAppPath = first.path
                }
            } else {
                self.selectedMacAppPath = ""
            }
            if !st.lan_ips.isEmpty {
                self.detectedLanIPs = st.lan_ips
            }
            if alsoInspectRemote && isMacPullURLValid {
                await checkMacRemoteManifest(savePreset: true, userTriggered: userTriggered)
            } else if userTriggered {
                let txt = st.installed ? "本地已安装 \(st.app_name ?? ".app")" : "本地尚未拉取 Mac .app"
                showNotice("已刷新 Mac 原生状态：\(txt)", isError: false)
            }
        } catch {
            showNotice("读取 Mac 原生包状态失败：\(error.localizedDescription)", isError: true)
        }
    }

    func checkMacRemoteManifest(savePreset: Bool = true, userTriggered: Bool = false) async {
        let norm = normalizedMacPullURL
        guard LanNetworkUtil.isValidHTTPURL(norm) else {
            macRemoteInspectError = "请输入合法的 http:// 或 https:// 局域网地址"
            if userTriggered { showNotice(macRemoteInspectError!, isError: true) }
            return
        }
        macInspectingRemote = true
        macRemoteInspectError = nil
        defer { macInspectingRemote = false }
        do {
            let res = try await bridge.runJSON(MacInspectResult.self, workspace: "", subcommandArgs: ["mac-inspect", "--url", norm, "--json"])
            self.macRemoteManifest = res.manifest
            self.macRemoteInspectError = nil
            if savePreset {
                upsertMacPreset(url: norm, label: res.manifest?.displayPackageTitle, manifest: res.manifest)
            }
            if userTriggered, let m = res.manifest {
                showNotice("远端包有效：\(m.displayPackageTitle)（\(Self.formatBytes(m.size))）", isError: false)
            }
        } catch {
            self.macRemoteManifest = nil
            self.macRemoteInspectError = error.localizedDescription
            if userTriggered {
                showNotice("校验远端地址失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    func pullMacApp(force: Bool = false) async {
        guard !isRunningTask else {
            showNotice("已有任务正在执行（\(currentTaskTitle)）", isError: true)
            return
        }
        let norm = normalizedMacPullURL
        guard LanNetworkUtil.isValidHTTPURL(norm) else {
            showNotice("请先输入合法的局域网拉取 URL", isError: true)
            return
        }
        var args = ["mac-pull", "--url", norm, "--stream"]
        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty {
            args.append(contentsOf: ["--install-dir", dir])
        }
        if force { args.append("--force") }
        let ok = await runStreamingTask(workspace: "", title: "拉取并安装 Mac .app", args: args)
        if ok {
            upsertMacPreset(url: norm, label: macRemoteManifest?.displayPackageTitle, manifest: macRemoteManifest)
            await refreshMacStatus(alsoInspectRemote: false)
        }
    }

    func launchMacApp(appPath: String? = nil) async {
        guard !isRunningTask else {
            showNotice("已有任务正在执行（\(currentTaskTitle)）", isError: true)
            return
        }
        let targetApp = appPath ?? selectedMacApp?.path ?? macStatus?.installed_app_path ?? ""
        if !targetApp.isEmpty {
            selectedMacAppPath = targetApp
        }
        var args = ["mac-launch", "--stream"]
        if !targetApp.isEmpty {
            args.append(contentsOf: ["--app-path", targetApp])
        }
        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty {
            args.append(contentsOf: ["--install-dir", dir])
        }
        let extra = effectiveMacLaunchArgs
        if !extra.isEmpty {
            args.append(contentsOf: ["--extra-args", extra])
        }
        let ok = await runStreamingTask(workspace: "", title: "启动 Mac 原生 .app", args: args)
        if ok {
            try? await Task.sleep(for: .seconds(0.8))
            await refreshMacStatus(alsoInspectRemote: false)
        }
    }

    var effectiveMacLaunchArgs: String {
        let userExtra = macExtraArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !userExtra.contains("-screen-fullscreen") {
            if macDisplayMode == "windowed" {
                parts.append("-screen-fullscreen 0")
            } else if macDisplayMode == "fullscreen" {
                parts.append("-screen-fullscreen 1")
            }
        }
        if !userExtra.contains("-screen-width") && !userExtra.contains("-screen-height") {
            let dims = macResolutionPreset.split(separator: "x")
            if dims.count == 2, let w = Int(dims[0]), let h = Int(dims[1]), w > 0, h > 0 {
                parts.append("-screen-width \(w) -screen-height \(h)")
            }
        }
        if !userExtra.isEmpty {
            parts.append(userExtra)
        }
        return parts.joined(separator: " ")
    }

    func killMacApp(appPath: String? = nil) async {
        let targetApp = appPath ?? selectedMacApp?.path ?? macStatus?.installed_app_path ?? ""
        var args = ["mac-kill", "--json"]
        if !targetApp.isEmpty {
            args.append(contentsOf: ["--app-path", targetApp])
        }
        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty {
            args.append(contentsOf: ["--install-dir", dir])
        }
        do {
            let res = try await bridge.runJSON(LauncherSimpleResult.self, workspace: "", subcommandArgs: args)
            showNotice(res.message ?? "已终止 Mac 应用进程", isError: !res.success)
            appendLog(level: "WARN", message: res.message ?? "已终止 Mac 应用进程")
            await refreshMacStatus(alsoInspectRemote: false)
        } catch {
            showNotice("强杀 Mac 应用失败：\(error.localizedDescription)", isError: true)
        }
    }

    func purgeMacApp(appPath: String? = nil) async {
        guard !isRunningTask else {
            showNotice("已有任务正在执行（\(currentTaskTitle)）", isError: true)
            return
        }
        let targetApp = appPath ?? selectedMacApp?.path ?? macStatus?.installed_app_path ?? ""
        var args = ["mac-purge", "--json"]
        if !targetApp.isEmpty {
            args.append(contentsOf: ["--app-path", targetApp])
        }
        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty {
            args.append(contentsOf: ["--install-dir", dir])
        }
        do {
            let res = try await bridge.runJSON(LauncherSimpleResult.self, workspace: "", subcommandArgs: args)
            let msg = res.message ?? "已清理本地 Mac 应用"
            appendLog(level: res.success ? "OK" : "FAIL", message: msg)
            showNotice(msg, isError: !res.success)
            if selectedMacAppPath == targetApp {
                selectedMacAppPath = ""
            }
            await refreshMacStatus(alsoInspectRemote: false)
        } catch {
            showNotice("清理失败：\(error.localizedDescription)", isError: true)
        }
    }

    func loadMacPlayerLog(appPath: String? = nil) async {
        let targetApp = appPath ?? selectedMacApp?.path ?? macStatus?.installed_app_path ?? ""
        var args = ["mac-player-log", "--tail", "150", "--json"]
        if !targetApp.isEmpty {
            args.append(contentsOf: ["--app-path", targetApp])
        }
        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty {
            args.append(contentsOf: ["--install-dir", dir])
        }
        do {
            let res = try await bridge.runJSON(LauncherPlayerLogResult.self, workspace: "", subcommandArgs: args)
            self.playerLogPath = res.path
            self.playerLogContent = res.content
        } catch {
            self.playerLogContent = "读取 Mac Player.log 失败：\(error.localizedDescription)"
        }
    }

    var effectiveMacInstallDirDisplay: String {
        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dir.isEmpty { return dir }
        if let stDir = macStatus?.install_dir, !stDir.isEmpty { return stDir }
        return "~/Games/XYY_Mac_Native"
    }

    // MARK: - 本地构建产物一键部署到 Mac 原生安装目录

    @discardableResult
    func deployLocalBuildToMacInstallDir(
        appPath: String,
        cl: String = "",
        buildTimestamp: String = "",
        packageName: String = ""
    ) async -> Bool {
        let trimmedApp = appPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedApp.isEmpty, FileManager.default.fileExists(atPath: trimmedApp) else {
            let msg = "未找到源应用包：\(appPath)"
            localBuild.showNotice(msg, isError: true)
            return false
        }
        guard !isRunningTask else {
            let msg = "当前已有任务执行中（\(currentTaskTitle)），请稍候再试"
            localBuild.showNotice(msg, isError: true)
            return false
        }

        let dir = macInstallDir.trimmingCharacters(in: .whitespacesAndNewlines)
        isDeployingLocalApp = true
        defer { isDeployingLocalApp = false }

        var args = ["mac-install-local", "--source-app", trimmedApp, "--stream"]
        if !dir.isEmpty { args += ["--install-dir", dir] }
        if !cl.isEmpty { args += ["--cl", cl] }
        if !buildTimestamp.isEmpty { args += ["--build-timestamp", buildTimestamp] }
        if !packageName.isEmpty { args += ["--package-name", packageName] }

        let displayName = packageName.isEmpty ? URL(fileURLWithPath: trimmedApp).lastPathComponent : packageName
        localBuild.showNotice("正在将 \(displayName) 实体部署到 Mac 原生目录…", isError: false)

        let ok = await runStreamingTask(workspace: "", title: "部署 \(displayName) 到 Mac 原生目录", args: args)
        await refreshMacStatus(alsoInspectRemote: false)
        if ok {
            lastDeployedPackageName = displayName
            localBuild.showNotice("已部署 \(displayName) 到 \(effectiveMacInstallDirDisplay)，可切到「Mac 原生 (.app)」启动", isError: false)
        } else {
            let errText = (noticeIsError ? noticeMessage : nil) ?? "部署到 Mac 原生目录失败"
            localBuild.showNotice(errText, isError: true)
        }
        return ok
    }

    // MARK: - 本机内网分享 (LAN Host)

    func publishLocalBuildToLanHost(
        appPath: String,
        cl: String = "",
        buildTimestamp: String = "",
        packageName: String = "",
        forceRepack: Bool = false
    ) {
        macShareAppPath = appPath
        startLanHostServer(forceRepack: forceRepack, cl: cl, buildTimestamp: buildTimestamp, packageName: packageName)
    }

    func startLanHostServer(
        forceRepack: Bool = false,
        cl: String = "",
        buildTimestamp: String = "",
        packageName: String = ""
    ) {
        let appPath = macShareAppPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) else {
            let msg = "请先选择有效的本地 .app 应用包"
            lanHostError = msg
            showNotice(msg, isError: true)
            return
        }
        lanHostStarting = true
        lanHostRunning = false
        lanHostError = nil
        lanHostURLs = []
        showLogDrawer = true
        appendLog(level: "INFO", message: "▶ 启动本机内网 HTTP 分发服务（端口 \(macHostPort)）：\(appPath)")

        lanHostBridge.start(
            appPath: appPath,
            port: macHostPort,
            forceRepack: forceRepack,
            cl: cl,
            buildTimestamp: buildTimestamp,
            packageName: packageName,
            onLine: { [weak self] line in
                Task { @MainActor [weak self] in
                    self?.handleLanHostStreamLine(line)
                }
            },
            onExit: { [weak self] code in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let wasRunning = self.lanHostRunning || self.lanHostStarting
                    self.lanHostRunning = false
                    self.lanHostStarting = false
                    if code != 0 && code != 130 && wasRunning {
                        let msg = self.lanHostError ?? "内网服务异常退出（exit=\(code)）"
                        self.lanHostError = msg
                        self.showNotice(msg, isError: true)
                    }
                }
            }
        )
    }

    func stopLanHostServer() {
        lanHostBridge.stop()
        killOrphanLanHostProcesses()
        lanHostRunning = false
        lanHostStarting = false
        appendLog(level: "WARN", message: "已请求停止本机内网 HTTP 分发服务")
    }

    func stopLanHostServerSync() {
        lanHostBridge.stopSync()
        killOrphanLanHostProcesses()
        lanHostRunning = false
        lanHostStarting = false
    }

    private func killOrphanLanHostProcesses() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", "xyy_launcher.py.*mac-serve"]
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        try? p.run()
    }

    /// 探测本机当前端口是否已有存活的 LAN Host 分发服务（如外部拉起或残留进程），有则自动同步状态。
    func probeExistingLanHost() async {
        guard !lanHostRunning && !lanHostStarting else { return }
        let port = macHostPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/manifest.json") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.2
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return }
            if let manifest = try? JSONDecoder().decode(MacAppManifest.self, from: data) {
                lanHostManifest = manifest
                lanHostPortActual = port
                lanHostRunning = true
                lanHostError = nil
                refreshDetectedLanIPs()
                let ips = detectedLanIPs.isEmpty ? ["127.0.0.1"] : detectedLanIPs
                lanHostURLs = ips.map { "http://\($0):\(port)/manifest.json" }
            }
        } catch {
            // 端口未监听属正常状态，静默忽略
        }
    }

    private func handleLanHostStreamLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let env = try? JSONDecoder().decode(LauncherStreamEnvelope.self, from: data) else {
            appendLog(level: "RAW", message: line)
            return
        }
        switch env.event {
        case "server_ready", "host_ready":
            lanHostStarting = false
            lanHostRunning = true
            lanHostError = nil
            if let p = env.port { lanHostPortActual = p }
            if let ips = env.lan_ips, !ips.isEmpty { detectedLanIPs = ips }
            if let urls = env.urls { lanHostURLs = urls }
            if let aurl = env.archive_url { lanHostArchiveURL = aurl }
            if let m = env.manifest { lanHostManifest = m }
            if let first = lanHostURLs.first {
                showNotice("内网分享服务已就绪：\(first)", isError: false)
            }
        case "log":
            appendLog(level: env.level ?? "INFO", message: env.message ?? "", ts: env.ts)
        case "progress":
            if !isRunningTask {
                if let st = env.stage, !st.isEmpty { progressStage = st }
                if let frac = env.fraction {
                    progressFraction = frac >= 0 ? min(max(frac, 0), 1) : nil
                }
                if let df = env.done_files { progressDoneFiles = df }
                if let tf = env.total_files { progressTotalFiles = tf }
                if let unit = env.item_unit, !unit.isEmpty { progressItemUnit = unit }
                if let db = env.done_bytes { progressDoneBytes = db }
                if let tb = env.total_bytes { progressTotalBytes = tb }
                if let cf = env.current_file { progressCurrentFile = cf }
            }
        case "result":
            lanHostStarting = false
            let ok = env.success ?? false
            if !ok {
                lanHostRunning = false
                let msg = env.error ?? env.message ?? "内网服务启动失败"
                lanHostError = msg
                showNotice(msg, isError: true)
            } else {
                lanHostRunning = false
            }
        default:
            break
        }
    }
}
