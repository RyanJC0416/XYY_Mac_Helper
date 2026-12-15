import Foundation
import UserNotifications

enum UpdateStatus: Equatable {
    case idle
    case checking
    case available(version: String, url: String)
    case downloading(progress: String)
    case downloaded(version: String)
    case installing
    case upToDate
    case error(String)
}

struct UpdateResult {
    let hasUpdate: Bool
    let currentVersion: String
    let latestVersion: String
    let downloadURL: String?
    let error: String?
}

enum Updater {
    static let repo = "RyanJC0416/XYY_Mac_Helper"
    static let assetName = "XYY_Mac_Helper.app.zip"

    static func currentVersion() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// 首次发现某个新版本时投递一条 macOS 系统通知（仅在 .app 包内生效，拒绝授权时静默跳过）
    static func notifyUpdateAvailable(version: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        let cur = currentVersion()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "XYY_Mac_Helper 有新版本 v\(version)"
            content.body = "当前 v\(cur)，点击通知或打开工作台顶部横幅即可一键更新。"
            content.sound = .default
            let req = UNNotificationRequest(identifier: "xyy.update.\(version)", content: content, trigger: nil)
            center.add(req, withCompletionHandler: nil)
        }
    }
    
    static func isAppTranslocated() -> Bool {
        guard let appPath = Bundle.main.bundleURL.path as String? else { return false }
        return appPath.contains("/AppTranslocation/") || (appPath.contains("/private/var/folders/") && appPath.contains("/T/"))
    }

    /// GitHub token。优先用 `gh auth token`（会随 gh 登录刷新），
    /// 其次才用 Keychain 里的 internet-password。
    /// 拿到的一定要校验：Keychain 里可能躺着早就撤销的 ghp_ token，
    /// 带上去反而让 GitHub 直接重置连接（curl exit 56），比匿名请求更糟。
    private static func githubToken() -> String? {
        if let token = runCapturing("/opt/homebrew/bin/gh", ["auth", "token"]), isValidToken(token) {
            return token
        }
        if let token = runCapturing("/usr/bin/security",
                                    ["find-internet-password", "-s", "github.com", "-w"]),
           isValidToken(token) {
            return token
        }
        return nil
    }

    private static func isValidToken(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.count >= 20, token.count <= 255 else { return false }
        guard !token.contains(" "), !token.contains("\n") else { return false }
        return token.hasPrefix("ghp_") || token.hasPrefix("gho_") || token.hasPrefix("ghu_")
            || token.hasPrefix("ghs_") || token.hasPrefix("ghr_") || token.hasPrefix("github_pat_")
    }

    private static func runCapturing(_ path: String, _ args: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = args
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return nil }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    static func check() async -> UpdateResult {
        let apiURL = "https://api.github.com/repos/\(repo)/releases/latest"

        // 公开仓库的 release 不需要鉴权。先匿名打（60 次/小时的额度足够这个 App 用），
        // 只有匿名被 rate limit 时才动用 token —— token 失效会把连接直接打挂（exit 56）。
        var api = shell(anonymousArgs(apiURL))
        var unauthorized = api.status == 401 || api.status == 403

        if api.failed, let token = githubToken() {
            var withToken = ["curl", "-sfL", "-m", "20", "-H", "Accept: application/vnd.github+json",
                             "-H", "Authorization: token \(token)"]
            withToken.append(apiURL)
            let retry = shell(withToken)
            if !retry.failed {
                api = retry
                unauthorized = false
            }
        }

        guard !api.failed else {
            let reason = unauthorized
                ? "GitHub 拒绝了当前凭据（token 可能已撤销）"
                : networkReason(api)
            return UpdateResult(hasUpdate: false, currentVersion: currentVersion(),
                                latestVersion: "", downloadURL: nil, error: reason)
        }
        if let msg = extractMessage(from: api.out), msg.lowercased().contains("rate limit") {
            return UpdateResult(hasUpdate: false, currentVersion: currentVersion(), latestVersion: "", downloadURL: nil, error: "GitHub API rate limit exceeded. Retry later.")
        }
        guard let tag = extractTag(from: api.out) else {
            return UpdateResult(hasUpdate: false, currentVersion: currentVersion(), latestVersion: "", downloadURL: nil, error: "Cannot parse release info")
        }
        let latest = tag.replacingOccurrences(of: "v", with: "")
        let current = currentVersion()
        let hasUpdate = isVersionGreater(latest, current)
        let url = extractDownloadURL(from: api.out, assetName: assetName)
        if hasUpdate && (url == nil || url!.isEmpty) {
            return UpdateResult(hasUpdate: true, currentVersion: current, latestVersion: latest, downloadURL: nil, error: "Update \(latest) found but \(assetName) is missing from the release")
        }
        return UpdateResult(
            hasUpdate: hasUpdate,
            currentVersion: current,
            latestVersion: latest,
            downloadURL: url,
            error: nil
        )
    }

    static func download(version: String, url: String) async -> String? {
        let updatesDir = AppPaths.supportDir.appendingPathComponent("updates")
        try? FileManager.default.createDirectory(at: updatesDir, withIntermediateDirectories: true)

        let zipPath = updatesDir.appendingPathComponent("XYY_Mac_Helper_\(version).zip").path
        let extractDir = updatesDir.appendingPathComponent("XYY_Mac_Helper_\(version)").path
        let fm = FileManager.default
        var lastError = "Download failed"

        for attempt in 1...3 {
            try? fm.removeItem(atPath: zipPath)
            try? fm.removeItem(atPath: extractDir)

            var curlArgs = [
                "curl", "-fL", "--retry", "3", "--retry-delay", "2",
                "--connect-timeout", "20", "--max-time", "180",
                "-A", "XYY-Mac-Helper/\(currentVersion())",
                "-o", zipPath, url
            ]
            if let token = githubToken(), !token.isEmpty {
                curlArgs.insert(contentsOf: ["-H", "Authorization: token \(token)"], at: 1)
            }

            var dl = shell(curlArgs)
            if dl.failed, curlArgs.contains("-H") {
                // gitHub 拒绝 token 时退回匿名下载
                let anonymous = curlArgs.filter { !$0.hasPrefix("Authorization:") && $0 != "-H" }
                let retry = shell(anonymous)
                if !retry.failed { dl = retry }
            }
            if dl.failed {
                lastError = "Download failed (attempt \(attempt)/3): \(networkReason(dl))"
                continue
            }

            guard fm.fileExists(atPath: zipPath) else {
                lastError = "Download failed (attempt \(attempt)/3): zip was not written"
                continue
            }
            let size = (try? fm.attributesOfItem(atPath: zipPath)[.size] as? NSNumber)?.intValue ?? 0
            if size < 1000 {
                lastError = "Download failed (attempt \(attempt)/3): zip too small (\(size) bytes)"
                continue
            }

            try? fm.createDirectory(atPath: extractDir, withIntermediateDirectories: true)
            let unzip = shell(["unzip", "-o", "-q", zipPath, "-d", extractDir])
            if unzip.failed {
                lastError = "Unzip failed (attempt \(attempt)/3): \(unzip.errorText)"
                continue
            }

            let newApp = (extractDir as NSString).appendingPathComponent("XYY_Mac_Helper.app")
            if fm.fileExists(atPath: newApp) {
                return nil
            }
            lastError = "Unzip failed (attempt \(attempt)/3): XYY_Mac_Helper.app missing in archive"
        }

        return lastError
    }

    static func install(version: String) -> String? {
        guard let appPath = Bundle.main.bundleURL.path as String? else {
            return "Cannot locate current app bundle"
        }
        
        // Detect App Translocation (macOS quarantine mechanism)
        if appPath.contains("/AppTranslocation/") || appPath.contains("/private/var/folders/") && appPath.contains("/T/") {
            return """
            Cannot update: App is running from a quarantined location.
            
            To fix:
            1. Move XYY_Mac_Helper.app to /Applications/
            2. Restart the app from /Applications/
            3. Try updating again
            
            This is a macOS security feature (App Translocation) that prevents updates from temporary locations.
            """
        }
        
        let appDir = (appPath as NSString).deletingLastPathComponent
        let updatesDir = AppPaths.supportDir.appendingPathComponent("updates")
        let extractDir = updatesDir.appendingPathComponent("XYY_Mac_Helper_\(version)").path

        let script = """
        #!/bin/bash
        LOG="\(updatesDir.path.replacingOccurrences(of: "\"", with: "\\\""))/install.log"
        exec > "$LOG" 2>&1
        echo "[$(date)] updater started"
        sleep 2

        APP="\(appPath.replacingOccurrences(of: "\"", with: "\\\""))"
        APPDIR="\(appDir.replacingOccurrences(of: "\"", with: "\\\""))"
        NEWAPP="\(extractDir.replacingOccurrences(of: "\"", with: "\\\""))/XYY_Mac_Helper.app"
        # 新包里的 app 名可能与当前不同（例如从 GpuSafeGuard.app 升上来），装到 NEWAPP 同名位置并打开它
        TARGET="$APPDIR/$(basename "$NEWAPP")"

        # Remove any stale backup
        rm -rf "$APP.old"

        # Move old app out of the way
        if ! mv "$APP" "$APP.old"; then
            echo "ERROR: mv old app failed"
            exit 1
        fi

        # Copy new app
        rm -rf "$TARGET"
        if ! cp -R "$NEWAPP" "$APPDIR/"; then
            echo "ERROR: cp -R failed"
            # Try to restore old app
            mv "$APP.old" "$APP" || true
            exit 1
        fi

        # Remove quarantine
        xattr -cr "$TARGET"

        # Open new app
        if ! open "$TARGET"; then
            echo "ERROR: open failed"
            exit 1
        fi

        echo "[$(date)] new app opened, cleaning up old"
        rm -rf "$APP.old" || true
        echo "[$(date)] updater done"
        """
        let scriptPath = updatesDir.appendingPathComponent("install.sh").path
        do {
            try script.write(toFile: scriptPath, atomically: true, encoding: String.Encoding.utf8)
            chmod(scriptPath, 0o755)
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/bash")
            task.arguments = [scriptPath]
            try task.run()
        } catch {
            return "Install script failed: \(error.localizedDescription)"
        }
        return nil
    }

    private static func extractTag(from json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = obj["tag_name"] as? String else {
            return nil
        }
        return tag
    }

    private static func extractMessage(from json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = obj["message"] as? String else {
            return nil
        }
        return msg
    }

    private static func extractDownloadURL(from json: String, assetName: String) -> String? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let assets = obj["assets"] as? [[String: Any]] else {
            return nil
        }
        for asset in assets {
            if let name = asset["name"] as? String, name == assetName,
               let url = asset["browser_download_url"] as? String {
                return url
            }
        }
        return nil
    }

    private static func isVersionGreater(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.split(separator: ".").compactMap { Int($0) }
        let b = rhs.split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(a.count, b.count) {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }

    private struct ShellResult {
        let out: String
        let err: String
        let status: Int32

        var failed: Bool { status != 0 }

        var errorText: String {
            let e = err.trimmingCharacters(in: .whitespacesAndNewlines)
            if !e.isEmpty { return e }
            let o = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !o.isEmpty { return o }
            return "exit \(status)"
        }
    }

    private static func anonymousArgs(_ url: String) -> [String] {
        ["curl", "-sfL", "-m", "20", "-H", "Accept: application/vnd.github+json", url]
    }

    /// 把 curl 退出码翻成人话，别再让 UI 显示 "exit 56"。
    private static func networkReason(_ r: ShellResult) -> String {
        let text = r.errorText
        if !text.isEmpty, !text.hasPrefix("exit ") { return text }
        switch r.status {
        case 6:  return "DNS 解析失败/无法解析 api.github.com"
        case 7:  return "连不上 GitHub（网络被拦截或断网）"
        case 28: return "请求 GitHub 超时"
        case 35: return "TLS 握手失败（可能被中间人拦截）"
        case 56: return "与 GitHub 的连接被重置（网络被拦截或代理异常）"
        case 22: return "GitHub 返回了错误状态（无 release 或地址失效）"
        default: return "网络请求失败（curl \(r.status)）"
        }
    }

    private static func shell(_ args: [String]) -> ShellResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe
        do {
            try task.run()
            task.waitUntilExit()
        } catch {
            return ShellResult(out: "", err: error.localizedDescription, status: -1)
        }
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return ShellResult(out: out, err: err, status: task.terminationStatus)
    }
}
