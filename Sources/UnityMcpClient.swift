import Foundation

struct UnityMcpLocalSettings: Codable, Equatable {
    let path: String
    let exists: Bool
    let autoStartServer: Bool
    let autoConnectExternalServer: Bool
}

struct UnityMcpDeploymentItem: Codable, Identifiable, Equatable {
    let id: String
    let label: String
    let path: String
    let config_exists: Bool
    let registered: Bool
}

struct UnityMcpStatus: Codable, Equatable {
    let success: Bool
    let workspace_root: String
    let unity_project: String
    let server_dll_exists: Bool
    let dotnet_path: String
    let bridge_port: Int
    let http_port: Int
    let http_url: String
    let unity_running: Bool
    let server_running: Bool
    let server_pid: Int
    let editor_connected: Bool
    let is_compiling: Bool
    let ready_for_tools: Bool
    let probe_error: String
    let local_settings: UnityMcpLocalSettings
    let deployments: [UnityMcpDeploymentItem]
    let message: String?
    let error: String?
}

struct UnityMcpActionResult: Codable {
    let success: Bool
    let message: String?
    let error: String?
}

enum UnityMcpBridge {
    static func scriptPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("unity_mcp/xyy_unity_mcp.py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/Resources/unity_mcp/xyy_unity_mcp.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        return nil
    }

    private static func runJSON<T: Decodable>(
        _ type: T.Type,
        workspace: String,
        unityProject: String,
        subcommandArgs: [String]
    ) async throws -> T {
        guard let script = scriptPath() else {
            throw NSError(domain: "XYYUnityMcp", code: 1, userInfo: [NSLocalizedDescriptionKey: "App 包内缺少 unity_mcp/xyy_unity_mcp.py"])
        }
        var args = ["-u", script]
        if !workspace.isEmpty { args += ["--workspace", workspace] }
        if !unityProject.isEmpty { args += ["--unity-project", unityProject] }
        args += subcommandArgs

        let procEnv = P4Runtime.processEnvironment()
        let outData = try await Task.detached(priority: .userInitiated) { () -> Data in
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
                if let decoded = try? JSONDecoder().decode(T.self, from: out) {
                    _ = decoded
                    return out
                }
                if let act = try? JSONDecoder().decode(UnityMcpActionResult.self, from: out),
                   let msg = act.error ?? act.message, !msg.isEmpty {
                    throw NSError(domain: "XYYUnityMcp", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
                }
                let txt = String(data: err, encoding: .utf8) ?? String(data: out, encoding: .utf8) ?? "Unity MCP 命令执行失败"
                throw NSError(domain: "XYYUnityMcp", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: txt.trimmingCharacters(in: .whitespacesAndNewlines)])
            }
            return out
        }.value

        return try JSONDecoder().decode(T.self, from: outData)
    }

    static func status(workspace: String, unityProject: String) async throws -> UnityMcpStatus {
        try await runJSON(UnityMcpStatus.self, workspace: workspace, unityProject: unityProject, subcommandArgs: ["status", "--json"])
    }

    static func ensure(workspace: String, unityProject: String, targets: [String] = []) async throws -> UnityMcpStatus {
        var args = ["ensure", "--wait-sec", "10", "--json"]
        if !targets.isEmpty {
            args.insert(contentsOf: ["--targets", targets.joined(separator: ",")], at: 1)
        }
        return try await runJSON(UnityMcpStatus.self, workspace: workspace, unityProject: unityProject, subcommandArgs: args)
    }

    static func deploy(workspace: String, unityProject: String, targets: [String]) async throws -> UnityMcpActionResult {
        let args = ["deploy", "--targets", targets.joined(separator: ","), "--json"]
        return try await runJSON(UnityMcpActionResult.self, workspace: workspace, unityProject: unityProject, subcommandArgs: args)
    }

    static func stop(workspace: String, unityProject: String) async throws -> UnityMcpActionResult {
        try await runJSON(UnityMcpActionResult.self, workspace: workspace, unityProject: unityProject, subcommandArgs: ["stop", "--json"])
    }
}
