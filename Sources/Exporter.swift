import Foundation

// MARK: - 灵枢导表台数据模型（与 Resources/exporter/xyy_exporter.py JSON 对齐）

struct ExporterSheetInfo: Codable, Identifiable, Hashable {
    let sheet_name: String
    let table_name: String
    let small_path: String
    let small_exists: Bool

    var id: String { "\(sheet_name)::\(table_name)" }
}

struct ExporterWorkbook: Codable, Identifiable, Hashable {
    let name: String
    let path: String
    let rel_path: String
    let category: String
    let sheets: [ExporterSheetInfo]
    let checked_out: Bool
    let checked_out_cl: String

    var id: String { path }

    private enum CodingKeys: String, CodingKey {
        case name, path, rel_path, category, sheets, checked_out, checked_out_cl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        path = try c.decode(String.self, forKey: .path)
        rel_path = try c.decode(String.self, forKey: .rel_path)
        category = try c.decode(String.self, forKey: .category)
        sheets = try c.decode([ExporterSheetInfo].self, forKey: .sheets)
        checked_out = try c.decodeIfPresent(Bool.self, forKey: .checked_out) ?? false
        checked_out_cl = try c.decodeIfPresent(String.self, forKey: .checked_out_cl) ?? ""
    }
}

struct ExporterPendingCL: Codable, Identifiable, Hashable {
    let cl: String
    let description: String
    let big_excels: [String]
    let small_excels: [String]
    let other_count: Int
    let has_data_bytes: Bool
    let total_files: Int

    var id: String { cl }
    var excelCount: Int { big_excels.count + small_excels.count }
    var shortDesc: String {
        let one = description.replacingOccurrences(of: "\n", with: " ")
        return one.count > 48 ? String(one.prefix(48)) + "…" : one
    }
}

struct ExporterBinFileStatus: Codable, Equatable {
    let exists: Bool
    let size: Int
    let mtime: String
    let writable: Bool
    let touched: Bool?
}

struct ExporterScanResult: Codable {
    let env: [String: String]
    let bincmd_ready: Bool
    let bincmd_status: String
    let bin_files: [String: ExporterBinFileStatus]
    let pending_cls: [ExporterPendingCL]
    let workbooks: [ExporterWorkbook]
}

struct ExporterSyncItem: Codable, Equatable {
    let depotFile: String
    let clientFile: String
    let haveRev: String
    let headRev: String
}

struct ExporterSyncCheck: Codable, Equatable {
    let up_to_date: [ExporterSyncItem]
    let stale: [ExporterSyncItem]
    let untracked: [String]
}

struct ExporterBinToolsResult: Codable, Equatable {
    let success: Bool
    let returncode: Int
    let fatal_errors: [String]
    let check_errors: [String]
    let check_error_details: [String]
    let warnings: [String]?
    let generated_bytes: [String: ExporterBinFileStatus]
    let elapsed: Double
}

struct ExporterRunResult: Codable, Equatable {
    let success: Bool
    let cl: String?
    let sync_check: ExporterSyncCheck
    let bintools: ExporterBinToolsResult?
    let checked_out_cl: String?
    let fatal_errors: [String]
    let elapsed: Double
}

// MARK: - 共享导表核心桥接

enum ExporterBridge {
    static func scriptPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("exporter/xyy_exporter.py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/Resources/exporter/xyy_exporter.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        return nil
    }

    static func workspaceRoot(from unityProjectPath: String) -> String? {
        guard !unityProjectPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: unityProjectPath).standardizedFileURL
        let comps = url.pathComponents
        if comps.count >= 3, comps.suffix(2) == ["client", "unity"] {
            return url.deletingLastPathComponent().deletingLastPathComponent().path
        }
        return nil
    }

    static func scan(unityProjectPath: String) async throws -> ExporterScanResult {
        guard let script = scriptPath() else {
            throw NSError(domain: "XYYExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "App 包内缺少 exporter/xyy_exporter.py"])
        }
        var args = ["-u", script]
        if let ws = workspaceRoot(from: unityProjectPath) {
            args.append(contentsOf: ["--workspace", ws])
        }
        args.append(contentsOf: ["scan", "--json"])

        let procEnv = P4Runtime.processEnvironment()
        let data = try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus != 0 {
                let errText = String(data: errData, encoding: .utf8) ?? "scan failed"
                throw NSError(domain: "XYYExporter", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: errText])
            }
            return outData
        }.value

        return try JSONDecoder().decode(ExporterScanResult.self, from: data)
    }

    static func runCommand(
        unityProjectPath: String,
        subcommandArgs: [String],
        onLog: @escaping @MainActor (String) -> Void
    ) async throws -> (exitCode: Int32, runResult: ExporterRunResult?, binResult: ExporterBinToolsResult?) {
        guard let script = scriptPath() else {
            throw NSError(domain: "XYYExporter", code: 1, userInfo: [NSLocalizedDescriptionKey: "App 包内缺少 exporter/xyy_exporter.py"])
        }
        var args = ["-u", script]
        if let ws = workspaceRoot(from: unityProjectPath) {
            args.append(contentsOf: ["--workspace", ws])
        }
        args.append(contentsOf: subcommandArgs)

        let procEnv = P4Runtime.processEnvironment()
        return try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = args
            proc.environment = procEnv

            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe

            let handle = pipe.fileHandleForReading
            var buffer = Data()
            var jsonLine: String? = nil

            let processLine: (String) -> Void = { line in
                if line.hasPrefix("__JSON_RESULT__=") {
                    jsonLine = String(line.dropFirst("__JSON_RESULT__=".count))
                } else if !line.isEmpty {
                    Task { @MainActor in onLog(line) }
                }
            }

            try proc.run()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.subdata(in: 0..<nl)
                    buffer.removeSubrange(0...nl)
                    if let text = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\r")) {
                        processLine(text)
                    }
                }
            }
            if !buffer.isEmpty, let tail = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: .newlines) {
                processLine(tail)
            }
            proc.waitUntilExit()

            var parsedRun: ExporterRunResult? = nil
            var parsedBin: ExporterBinToolsResult? = nil
            if let jl = jsonLine, let jd = jl.data(using: .utf8) {
                parsedRun = try? JSONDecoder().decode(ExporterRunResult.self, from: jd)
                if parsedRun == nil {
                    parsedBin = try? JSONDecoder().decode(ExporterBinToolsResult.self, from: jd)
                }
            }
            return (proc.terminationStatus, parsedRun, parsedBin)
        }.value
    }
}
