import Foundation
import AppKit

/// 管理内嵌「技能数值调参台」本地 loopback Python 服务的生命周期。
/// 仅监听 127.0.0.1 随机空闲端口 + 每次启动随机 Token，应用退出时同步清理进程。
@MainActor
final class SkillDamageStore: ObservableObject {
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var isStarting: Bool = false
    @Published private(set) var serverURL: URL? = nil
    @Published private(set) var lastError: String? = nil
    @Published private(set) var activeWorkspace: String = ""

    private var process: Process? = nil
    private var generation: Int = 0

    static func serverScriptPath() -> String? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("skill_damage/skill_damage_server.py"),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled.path
        }
        let devFallback = FileManager.default.currentDirectoryPath + "/Resources/skill_damage/skill_damage_server.py"
        if FileManager.default.fileExists(atPath: devFallback) {
            return devFallback
        }
        return nil
    }

    func ensureStarted(unityProjectPath: String) {
        guard let ws = ExporterBridge.workspaceRoot(from: unityProjectPath) else {
            lastError = "未检测到有效的 Perforce 工作区路径（请先在「设置」中配置 client/unity 目录）。"
            return
        }
        if isRunning, activeWorkspace == ws, let proc = process, proc.isRunning, serverURL != nil {
            return
        }
        if isStarting, activeWorkspace == ws {
            return
        }
        restart(workspace: ws)
    }

    func restart(unityProjectPath: String) {
        guard let ws = ExporterBridge.workspaceRoot(from: unityProjectPath) else {
            lastError = "未检测到有效的 Perforce 工作区路径（请先在「设置」中配置 client/unity 目录）。"
            return
        }
        restart(workspace: ws)
    }

    private func restart(workspace: String) {
        _terminateProcess()
        guard let script = Self.serverScriptPath() else {
            lastError = "App 包内缺少 skill_damage/skill_damage_server.py"
            return
        }

        generation += 1
        let myGen = generation
        activeWorkspace = workspace
        isStarting = true
        lastError = nil
        serverURL = nil

        var args = ["-u", script, "--workspace", workspace, "--port", "0"]
        if let exp = ExporterBridge.scriptPath() {
            args.append(contentsOf: ["--exporter-script", exp])
        }
        let env = P4Runtime.processEnvironment()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = args
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        proc.terminationHandler = { [weak self] p in
            Task { @MainActor [weak self] in
                guard let self, self.generation == myGen else { return }
                let wasStarting = self.isStarting
                self.isRunning = false
                self.isStarting = false
                self.process = nil
                if wasStarting && self.serverURL == nil {
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    self.lastError = errStr.isEmpty ? "技能数值服务异常退出 (code \(p.terminationStatus))" : errStr
                }
            }
        }

        do {
            try proc.run()
        } catch {
            isStarting = false
            lastError = "启动 Python 后端失败：\(error.localizedDescription)"
            return
        }
        self.process = proc

        // 后台读取首行 READY {"port":..., "token":...}
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fh = outPipe.fileHandleForReading
            var buffer = Data()
            var readyLine: String? = nil
            while true {
                let chunk = fh.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                if let text = String(data: buffer, encoding: .utf8),
                   let nl = text.firstIndex(of: "\n") {
                    readyLine = String(text[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
            Task { @MainActor [weak self] in
                guard let self, self.generation == myGen else { return }
                guard let line = readyLine, line.hasPrefix("READY ") else {
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    self.isStarting = false
                    self.lastError = errStr.isEmpty ? "后端未返回 READY 握手信号" : errStr
                    self._terminateProcess()
                    return
                }
                let jsonPart = String(line.dropFirst(6))
                if let data = jsonPart.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let port = obj["port"] as? Int {
                    let token = (obj["token"] as? String) ?? ""
                    var comps = URLComponents()
                    comps.scheme = "http"
                    comps.host = "127.0.0.1"
                    comps.port = port
                    comps.path = "/"
                    if !token.isEmpty {
                        comps.queryItems = [URLQueryItem(name: "token", value: token)]
                    }
                    self.serverURL = comps.url
                    self.isRunning = true
                    self.isStarting = false
                    self.lastError = nil
                } else {
                    self.isStarting = false
                    self.lastError = "解析后端握手信息失败：\(jsonPart)"
                    self._terminateProcess()
                }
            }
        }
    }

    func openInDefaultBrowser() {
        if let url = serverURL {
            NSWorkspace.shared.open(url)
        }
    }

    /// 供 applicationWillTerminate 主线程同步调用
    func terminateNow() {
        _terminateProcess()
    }

    private func _terminateProcess() {
        generation += 1
        if let p = process {
            if p.isRunning {
                p.terminate()
            }
            process = nil
        }
        isRunning = false
        isStarting = false
        serverURL = nil
    }
}
