import Foundation
import AppKit

// MARK: - 灵枢 · 工具台定义（QA御令台 + PSP 打版本 + BinTools 常驻服务）

struct LingshuToolSpec: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let symbol: String
    let exeName: String
    let relWorkDir: String
    let pattern: String

    func workDir(workspaceRoot: String) -> String {
        URL(fileURLWithPath: workspaceRoot).appendingPathComponent(relWorkDir).path
    }

    func exePath(workspaceRoot: String) -> String {
        workDir(workspaceRoot: workspaceRoot) + "/" + exeName
    }
}

struct LingshuToolRow: Identifiable, Equatable {
    let spec: LingshuToolSpec
    var running: Bool
    var exists: Bool
    var id: String { spec.id }
}

enum LingshuToolsCatalog {
    static let all: [LingshuToolSpec] = [
        LingshuToolSpec(
            id: "qagm",
            title: "QA御令台",
            subtitle: "GM 指令 · NPC 调试 · 实时监控",
            symbol: "wrench.and.screwdriver",
            exeName: "QAGMPanel.exe",
            relWorkDir: "client/dev/tools/qagm/Build",
            pattern: "QAGMPanel.exe"
        ),
        LingshuToolSpec(
            id: "psp",
            title: "PSP 打版本",
            subtitle: "服务器版本构建 · 资源检查",
            symbol: "shippingbox",
            exeName: "PSP_CS.exe",
            relWorkDir: "client/dev/design/tools/psp_cs",
            pattern: "PSP_CS.exe"
        ),
    ]
}

enum CrossOverWine {
    static let crossOverBin = "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine"
    static let bottle = "QAGM"

    static var available: Bool {
        FileManager.default.isExecutableFile(atPath: crossOverBin)
    }

    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["CX_BOTTLE"] = bottle
        for key in ["http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"] {
            env.removeValue(forKey: key)
        }
        env["NO_PROXY"] = "127.0.0.1,localhost,::1"
        env["no_proxy"] = "127.0.0.1,localhost,::1"
        return env
    }

    static func isRunning(pattern: String) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-f", pattern]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    static func snapshotRows(workspaceRoot: String) -> [LingshuToolRow] {
        let fm = FileManager.default
        return LingshuToolsCatalog.all.map { spec in
            LingshuToolRow(
                spec: spec,
                running: isRunning(pattern: spec.pattern),
                exists: fm.fileExists(atPath: spec.exePath(workspaceRoot: workspaceRoot))
            )
        }
    }

    static func launch(_ spec: LingshuToolSpec, workspaceRoot: String) -> String? {
        guard available else { return "找不到 CrossOver，请先安装。" }
        let exe = spec.exePath(workspaceRoot: workspaceRoot)
        guard FileManager.default.fileExists(atPath: exe) else {
            return "找不到 \(spec.exeName)，工作区卷可能未挂载。"
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: crossOverBin)
        task.arguments = [exe]
        task.currentDirectoryURL = URL(fileURLWithPath: spec.workDir(workspaceRoot: workspaceRoot))
        task.environment = environment()
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            return nil
        } catch {
            return "启动失败：\(error.localizedDescription)"
        }
    }

    static func stop(_ spec: LingshuToolSpec) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        task.arguments = ["-f", spec.pattern]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }
}

// MARK: - 独立日志与报错解析存储（彻底隔离高频日志，不触发 AppState / 大表树重绘）

struct BinToolsDiagnostic: Identifiable, Equatable {
    let id = UUID()
    let category: String
    let tableName: String
    let filePath: String
    let detail: String
    let isError: Bool

    var formattedLine: String {
        if !tableName.isEmpty && !detail.isEmpty {
            return "[\(category)] \(tableName) → \(detail)"
        } else if !tableName.isEmpty {
            return "[\(category)] \(tableName)"
        } else {
            return "[\(category)] \(detail)"
        }
    }
}

/// 解析 ConsoleGUIHandler 缩进构建日志树，把父节点表文件名和换行后的 `[Sheet:...]` 配对。
final class BinToolsLogParser {
    private var inBuildLog = false
    private var currentCat = ""
    private var pendingFile = ""
    private var pendingTag = ""
    private var lastTable = ""

    func reset() {
        inBuildLog = false
        currentCat = ""
        pendingFile = ""
        pendingTag = ""
        lastTable = ""
    }

    func feed(_ line: String, into diagnostics: inout [BinToolsDiagnostic]) {
        let s = line.trimmingCharacters(in: .whitespacesAndNewlines)

        if !inBuildLog {
            if s.isEmpty { return }
            if s == "构建日志:" {
                inBuildLog = true
                currentCat = ""
                pendingFile = ""
                pendingTag = ""
                lastTable = ""
                return
            }
            let fatalTokens = ["无法创建文件", "无法写入", "Can't Open Config File", "Unhandled exception", "Fatal error", "生成client bianray bin遇到错误"]
            if fatalTokens.contains(where: { s.contains($0) }) {
                var tbl = ""
                if let r = s.range(of: "table name = ") {
                    tbl = String(s[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                appendUnique(
                    BinToolsDiagnostic(category: "致命错误", tableName: tbl, filePath: "", detail: s, isError: true),
                    to: &diagnostics
                )
            }
            return
        }

        if s.isEmpty || line.hasPrefix("Time Cost[") || line.hasPrefix("Last MakeBin") {
            flushPending(detail: "", into: &diagnostics)
            inBuildLog = false
            return
        }

        if let barIdx = line.range(of: "| ") {
            let prefix = line[..<barIdx.lowerBound]
            if prefix.allSatisfy({ $0 == " " }) {
                let indent = prefix.count
                let text = String(line[barIdx.upperBound...]).trimmingCharacters(in: .whitespaces)
                if indent <= 4 {
                    flushPending(detail: "", into: &diagnostics)
                    lastTable = ""
                    if let paren = text.firstIndex(of: "(") {
                        currentCat = String(text[..<paren]).trimmingCharacters(in: .whitespaces)
                    } else {
                        currentCat = text
                    }
                } else if indent <= 8 {
                    flushPending(detail: "", into: &diagnostics)
                    lastTable = ""
                    if looksLikePath(text) {
                        pendingFile = text
                    } else {
                        pendingTag = text
                    }
                } else {
                    if !pendingFile.isEmpty {
                        flushPending(detail: "", into: &diagnostics)
                    }
                    if looksLikePath(text) {
                        pendingFile = text
                    } else {
                        record(tablePart: pendingTag.isEmpty ? lastTable : pendingTag, detail: text, into: &diagnostics)
                    }
                }
                return
            }
        }

        // PublicHelper.ErrorMsg.DumpMsg 在表路径后硬插入的 \n 续行（含 [Sheet:...] 坐标与原因）
        flushPending(detail: s, into: &diagnostics)
    }

    func finish(into diagnostics: inout [BinToolsDiagnostic]) {
        flushPending(detail: "", into: &diagnostics)
        inBuildLog = false
    }

    private func looksLikePath(_ text: String) -> Bool {
        text.contains(".xlsx") || text.contains(".xls") || text.contains(".xml") || text.contains("/") || text.contains("\\")
    }

    private func flushPending(detail: String, into diagnostics: inout [BinToolsDiagnostic]) {
        if !pendingFile.isEmpty {
            record(tablePart: pendingFile, detail: detail, into: &diagnostics)
            pendingFile = ""
            pendingTag = ""
        } else if !detail.isEmpty {
            record(tablePart: pendingTag, detail: detail, into: &diagnostics)
            pendingTag = ""
        } else if !pendingTag.isEmpty && !currentCat.isEmpty {
            record(tablePart: "", detail: pendingTag, into: &diagnostics)
            pendingTag = ""
        }
    }

    private func record(tablePart: String, detail: String, into diagnostics: inout [BinToolsDiagnostic]) {
        let cat = currentCat.isEmpty ? "Error" : currentCat
        let filePath = tablePart.contains("/") || tablePart.contains("\\") ? tablePart : ""
        var tbl = filePath.isEmpty ? tablePart : (filePath as NSString).lastPathComponent
        if !tbl.isEmpty {
            lastTable = tbl
        } else if !lastTable.isEmpty {
            tbl = lastTable
        }
        let item = BinToolsDiagnostic(category: cat, tableName: tbl, filePath: filePath, detail: detail, isError: true)
        appendUnique(item, to: &diagnostics)
    }

    private func appendUnique(_ item: BinToolsDiagnostic, to list: inout [BinToolsDiagnostic]) {
        if !list.contains(where: { $0.formattedLine == item.formattedLine }) {
            list.append(item)
        }
    }
}

@MainActor
final class ExporterLogStore: ObservableObject {
    @Published var logs: [String] = []
    @Published var diagnostics: [BinToolsDiagnostic] = []

    private let parser = BinToolsLogParser()
    private static let maxLines = 500

    func beginRun(initialMessage: String) {
        parser.reset()
        diagnostics.removeAll()
        logs = [initialMessage]
    }

    func clear() {
        parser.reset()
        diagnostics.removeAll()
        logs.removeAll()
    }

    func appendBatch(_ lines: [String], parseBuildTree: Bool) {
        guard !lines.isEmpty else { return }

        var sawVerdict = false
        if parseBuildTree {
            var next = diagnostics
            for l in lines {
                if l == "[WATCH_BUILD_START]" {
                    parser.reset()
                    next.removeAll()
                } else if l == "[WATCH_BUILD_DONE]" || l == "[WATCH_READY]" {
                    parser.finish(into: &next)
                    sawVerdict = true
                } else {
                    parser.feed(l, into: &next)
                }
            }
            if next != diagnostics {
                diagnostics = next
            }
        }

        let visibleLines = lines.filter { !Self.isWindowsNoiseLine($0) }
        if !visibleLines.isEmpty {
            logs.append(contentsOf: visibleLines)
        }
        if sawVerdict {
            let errCount = diagnostics.filter(\.isError).count
            logs.append(errCount > 0
                ? "[FAIL] 本轮校验发现 \(errCount) 项错误，请查看上方诊断列表定位表名与 Sheet"
                : "[OK] 本轮校验通过：0 Error（data.bytes 已就绪）")
        }
        if logs.count > Self.maxLines {
            logs.removeFirst(logs.count - Self.maxLines)
        }
    }

    private static func isWindowsNoiseLine(_ line: String) -> Bool {
        var s = line.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<2 where s.hasPrefix("| ") {
            s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        }
        return s == "bat Error"
    }

    func applyRunResult(runRes: ExporterRunResult?, binRes: ExporterBinToolsResult?) {
        var next: [BinToolsDiagnostic] = []
        if let r = runRes {
            for s in r.sync_check.stale {
                let name = (s.clientFile as NSString).lastPathComponent
                next.append(BinToolsDiagnostic(
                    category: "过期未拉新",
                    tableName: name,
                    filePath: s.clientFile,
                    detail: "本地 #\(s.haveRev) 落后于最新 #\(s.headRev)，请先 p4 sync",
                    isError: true
                ))
            }
            for e in r.fatal_errors {
                next.append(Self.parsePreformattedDiagnostic(e, fallbackCat: "致命错误", isError: true))
            }
            if let b = r.bintools {
                Self.appendBinDiagnostics(b, into: &next)
            }
        } else if let b = binRes {
            Self.appendBinDiagnostics(b, into: &next)
        }
        diagnostics = next
    }

    private static func appendBinDiagnostics(_ b: ExporterBinToolsResult, into list: inout [BinToolsDiagnostic]) {
        for e in b.fatal_errors {
            let d = parsePreformattedDiagnostic(e, fallbackCat: "Error", isError: true)
            if !list.contains(where: { $0.formattedLine == d.formattedLine }) { list.append(d) }
        }
        for e in b.check_errors {
            let d = parsePreformattedDiagnostic(e, fallbackCat: "Check Error", isError: true)
            if !list.contains(where: { $0.formattedLine == d.formattedLine }) { list.append(d) }
        }
        for e in b.check_error_details {
            let d = parsePreformattedDiagnostic(e, fallbackCat: "Check Error", isError: true)
            if !list.contains(where: { $0.formattedLine == d.formattedLine }) { list.append(d) }
        }
        for w in (b.warnings ?? []) {
            list.append(BinToolsDiagnostic(category: "提示", tableName: "", filePath: "", detail: w, isError: false))
        }
    }

    private static func parsePreformattedDiagnostic(_ raw: String, fallbackCat: String, isError: Bool) -> BinToolsDiagnostic {
        // 解析 "[Check Error] Global_xxx.xlsx → [Sheet:...]..."
        if raw.hasPrefix("["), let close = raw.firstIndex(of: "]") {
            let cat = String(raw[raw.index(after: raw.startIndex)..<close])
            let rest = raw[raw.index(after: close)...].trimmingCharacters(in: .whitespaces)
            if let arrow = rest.range(of: " → ") {
                let tbl = String(rest[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
                let det = String(rest[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
                return BinToolsDiagnostic(category: cat, tableName: tbl, filePath: "", detail: det, isError: isError)
            }
            return BinToolsDiagnostic(category: cat, tableName: "", filePath: "", detail: rest, isError: isError)
        }
        return BinToolsDiagnostic(category: fallbackCat, tableName: "", filePath: "", detail: raw, isError: isError)
    }
}

// MARK: - BinTools 常驻自动监听服务（沿用原版 StartMgr + FileChangeMonitor 1 秒防抖增量策略，nice 降优后台跑）

enum BinToolsServiceState: Equatable {
    case stopped
    case starting
    case watching
    case building
    case error(String)

    var isActive: Bool {
        switch self {
        case .starting, .watching, .building: return true
        case .stopped, .error: return false
        }
    }

    var label: String {
        switch self {
        case .stopped: return "未开启"
        case .starting: return "后台预热中…"
        case .watching: return "监听中（1s 防抖）"
        case .building: return "增量构建中…"
        case .error(let msg): return "异常: \(msg)"
        }
    }
}

final class BinToolsWatchService {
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
        workspaceRoot: String,
        onBatch: @escaping @Sendable ([String]) -> Void,
        onState: @escaping @Sendable (BinToolsServiceState) -> Void
    ) {
        stop()

        let myGen: UInt64 = withLock {
            self.generation &+= 1
            return self.generation
        }

        onState(.starting)
        onBatch(["[服务] 正在后台低优先级启动 BinTools 常驻监听服务（首次加载全量表约 15s）..."])

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let isCurrent: () -> Bool = { self.withLock { self.generation == myGen } }
            guard isCurrent() else { return }

            let fm = FileManager.default
            let bincmdDir = URL(fileURLWithPath: workspaceRoot)
                .appendingPathComponent("client/dev/design/tools/Output_BinTools/macos-arm64")
            let bincmdExe = bincmdDir.appendingPathComponent("BinCmd")
            let dstCore = bincmdDir.appendingPathComponent("BinCore.dll")

            if let bundledDir = Bundle.main.resourceURL?.appendingPathComponent("bincmd/macos-arm64"),
               fm.fileExists(atPath: bundledDir.appendingPathComponent("BinCmd").path) {
                try? fm.createDirectory(at: bincmdDir, withIntermediateDirectories: true)
                if let files = try? fm.contentsOfDirectory(at: bundledDir, includingPropertiesForKeys: [.contentModificationDateKey]) {
                    for src in files {
                        var isDir: ObjCBool = false
                        if fm.fileExists(atPath: src.path, isDirectory: &isDir), isDir.boolValue { continue }
                        let dst = bincmdDir.appendingPathComponent(src.lastPathComponent)
                        let srcDate = (try? src.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantFuture
                        let dstDate = (try? dst.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                        if !fm.fileExists(atPath: dst.path) || srcDate > dstDate {
                            try? fm.removeItem(at: dst)
                            try? fm.copyItem(at: src, to: dst)
                        }
                    }
                }
            }

            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let extra = [home + "/.local/bin", "/usr/local/share/dotnet", "/opt/homebrew/bin", "/usr/local/bin"]
            let oldPath = env["PATH"] ?? "/usr/bin:/bin"
            env["PATH"] = (extra + [oldPath]).joined(separator: ":")
            if fm.fileExists(atPath: "/usr/local/share/dotnet") {
                env["DOTNET_ROOT"] = "/usr/local/share/dotnet"
            }
            env["DOTNET_ROLL_FORWARD"] = "Major"

            // 若 BinTools 源码比本地 BinCore.dll 新，启动 --watch 前先自动重编 OSX-arm64
            let latestSrc = Self.latestBinToolsSourceMtime(workspaceRoot: workspaceRoot)
            let dstCoreDate = (try? dstCore.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            let needsRebuild = !fm.fileExists(atPath: bincmdExe.path)
                || !fm.fileExists(atPath: dstCore.path)
                || latestSrc.timeIntervalSince(dstCoreDate) > 1.0
            if needsRebuild {
                let csproj = URL(fileURLWithPath: workspaceRoot)
                    .appendingPathComponent("client/dev/tools/BinTools/BinCmd/BinCmd.csproj").path
                let dotnetCandidates = [
                    "/usr/local/share/dotnet/dotnet",
                    "/opt/homebrew/bin/dotnet",
                    "/usr/local/bin/dotnet",
                ]
                if fm.fileExists(atPath: csproj),
                   let dotnetPath = dotnetCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) {
                    onBatch(["[服务] 检测到 BinTools 源码更新，正在自动编译 OSX-arm64..."])
                    try? fm.createDirectory(at: bincmdDir, withIntermediateDirectories: true)
                    let buildProc = Process()
                    buildProc.executableURL = URL(fileURLWithPath: dotnetPath)
                    buildProc.arguments = ["build", csproj, "-c", "OSX-arm64", "-r", "osx-arm64", "-o", bincmdDir.path]
                    buildProc.environment = env
                    let buildOut = Pipe()
                    buildProc.standardOutput = buildOut
                    buildProc.standardError = buildOut
                    if (try? buildProc.run()) != nil {
                        buildProc.waitUntilExit()
                        if buildProc.terminationStatus == 0 {
                            onBatch(["[服务] BinTools OSX-arm64 自动重编完成"])
                        } else {
                            let errData = buildOut.fileHandleForReading.readDataToEndOfFile()
                            let errTail = String(data: errData, encoding: .utf8)?.suffix(300) ?? ""
                            onBatch(["[WARN] BinTools 自动重编失败（exit \(buildProc.terminationStatus)），将继续使用现有 BinCmd：\(errTail)"])
                        }
                    }
                } else if fm.fileExists(atPath: bincmdExe.path) {
                    onBatch(["[WARN] 检测到 BinTools 源码更新，但本机未安装 .NET SDK，将继续使用现有 BinCmd"])
                }
            }

            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bincmdExe.path)

            guard isCurrent() else { return }
            guard fm.isExecutableFile(atPath: bincmdExe.path) else {
                onState(.error("找不到 macOS 原生 BinCmd"))
                return
            }

            let proc = Process()
            if fm.isExecutableFile(atPath: "/usr/bin/nice") {
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
                proc.arguments = ["-n", "10", bincmdExe.path, "--watch"]
            } else {
                proc.executableURL = bincmdExe
                proc.arguments = ["--watch"]
            }
            proc.currentDirectoryURL = bincmdDir
            proc.environment = env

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
                    onState(.error(error.localizedDescription))
                }
                return
            }

            let handle = outPipe.fileHandleForReading
            var buffer = Data()
            var batch: [String] = []
            var lastFlush = Date()

            let flushIfNeeded: (Bool) -> Void = { force in
                if !batch.isEmpty && (force || Date().timeIntervalSince(lastFlush) >= 0.2 || batch.count >= 40) {
                    let sending = batch
                    batch.removeAll(keepingCapacity: true)
                    lastFlush = Date()
                    if isCurrent() {
                        onBatch(sending)
                    }
                }
            }

            let processLine: (String) -> Void = { line in
                if line == "[WATCH_READY]" {
                    batch.append("[WATCH_READY]")
                    batch.append("[服务] BinTools 已就绪，正在低优先监听 excel / rule / BinToolsConfig 变更")
                    flushIfNeeded(true)
                    if isCurrent() { onState(.watching) }
                } else if line == "[WATCH_BUILD_START]" {
                    batch.append("[WATCH_BUILD_START]")
                    flushIfNeeded(true)
                    if isCurrent() { onState(.building) }
                } else if line == "[WATCH_BUILD_DONE]" {
                    batch.append("[WATCH_BUILD_DONE]")
                    flushIfNeeded(true)
                    if isCurrent() { onState(.watching) }
                } else if !line.isEmpty {
                    batch.append(line)
                    flushIfNeeded(false)
                }
            }

            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: 0..<nl)
                    buffer.removeSubrange(0...nl)
                    if let text = String(data: lineData, encoding: .utf8)?
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\r")) {
                        processLine(text)
                    }
                }
                flushIfNeeded(false)
            }
            if !buffer.isEmpty,
               let tail = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: .newlines) {
                processLine(tail)
            }
            flushIfNeeded(true)
            proc.waitUntilExit()
            let code = proc.terminationStatus
            let stillCurrent = self.withLock { () -> Bool in
                guard self.generation == myGen else { return false }
                self.process = nil
                self.stdinPipe = nil
                return true
            }
            if stillCurrent {
                onState(code == 0 ? .stopped : .error("退出码 \(code)"))
            }
        }
    }

    func triggerRun() {
        let pipe = withLock { stdinPipe }
        guard let pipe, let data = "run\n".data(using: .utf8) else { return }
        try? pipe.fileHandleForWriting.write(contentsOf: data)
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
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.8) {
                if proc.isRunning { proc.terminate() }
            }
        }
    }

    private static func latestBinToolsSourceMtime(workspaceRoot: String) -> Date {
        let fm = FileManager.default
        var latest = Date.distantPast
        for sub in ["BinCore", "BinCmd"] {
            let base = URL(fileURLWithPath: workspaceRoot)
                .appendingPathComponent("client/dev/tools/BinTools/\(sub)")
            guard let enumerator = fm.enumerator(
                at: base,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                if let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]) {
                    if vals.isDirectory == true {
                        if name == "bin" || name == "obj" {
                            enumerator.skipDescendants()
                        }
                        continue
                    }
                    if name.hasSuffix(".cs") || name.hasSuffix(".csproj"),
                       let mt = vals.contentModificationDate, mt > latest {
                        latest = mt
                    }
                }
            }
        }
        return latest
    }
}
