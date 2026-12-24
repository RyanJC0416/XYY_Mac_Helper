import Foundation
import SwiftUI
import AppKit

enum BusyKind: String, Hashable, Sendable {
    case watchdog, p4
    case injector, apply
}

enum HelperNavSection: String, CaseIterable, Identifiable, Hashable {
    case overview
    case exporter
    case submit
    case tapd
    case qagm
    case psp
    case launcher
    case renderAdapt
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "总览"
        case .exporter: return "导表工具"
        case .submit: return "提交工具"
        case .tapd: return "TAPD 看板"
        case .qagm: return "QA 御令台"
        case .psp: return "PSP 版本"
        case .launcher: return "打包版"
        case .renderAdapt: return "Mac 适配"
        case .settings: return "设置"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "shield.lefthalf.filled"
        case .exporter: return "tablecells"
        case .submit: return "paperplane.fill"
        case .tapd: return "checklist"
        case .qagm: return "wand.and.stars"
        case .psp: return "shippingbox.fill"
        case .launcher: return "play.desktopcomputer"
        case .renderAdapt: return "cpu"
        case .settings: return "gearshape"
        }
    }

    static var workspaceItems: [HelperNavSection] {
        [.overview, .exporter, .submit, .tapd, .qagm, .psp, .launcher]
    }

    static var systemItems: [HelperNavSection] {
        [.renderAdapt, .settings]
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var p4Binary: String { didSet { UserDefaults.standard.set(p4Binary, forKey: DefaultsKey.p4Binary) } }
    @Published var p4Port: String { didSet { UserDefaults.standard.set(p4Port, forKey: DefaultsKey.p4Port) } }
    @Published var p4Client: String { didSet { UserDefaults.standard.set(p4Client, forKey: DefaultsKey.p4Client) } }
    @Published var p4User: String { didSet { UserDefaults.standard.set(p4User, forKey: DefaultsKey.p4User) } }
    @Published var unityProjectPath: String { didSet { UserDefaults.standard.set(unityProjectPath, forKey: DefaultsKey.unityProjectPath) } }
    @Published var unityEditorBinary: String { didSet { UserDefaults.standard.set(unityEditorBinary, forKey: DefaultsKey.unityEditorBinary) } }
    @Published var defaultChangelist: String { didSet { UserDefaults.standard.set(defaultChangelist, forKey: DefaultsKey.defaultChangelist) } }
    @Published var p4Password: String { didSet { UserDefaults.standard.set(p4Password, forKey: DefaultsKey.p4Password) } }

    @Published var watchdogStatus: WatchdogStatus = WatchdogStatus(running: false, pid: nil, raw: "(unknown)")
    @Published var watchdogLogTail: String = ""
    @Published var watchdogLastError: String = ""
    @Published var lastKillEvent: KillEvent? = nil
    @Published var watchdogRunningConfig: WatchdogConfig? = nil

    @Published var p4Env: P4Env = P4Env()
    @Published var p4Error: String? = nil
    @Published var p4Clients: [P4ClientInfo] = []
    @Published var p4ClientsLoading: Bool = false
    @Published var p4ClientsError: String? = nil
    private var p4ClientsFetchedAt: Date? = nil
    @Published var changelists: [P4Changelist] = []
    @Published var newChangelistError: String? = nil

    @Published var injectorTargets: [InjectorTarget] = UnityInjector.innerSafeSpecs
    @Published var lastApplyResults: [InjectorResult] = []
    @Published var processList: String = ""
    @Published var unityProcesses: UnityProcessSnapshot = UnityProcessSnapshot()
    @Published var injectorCheckedAt: Date? = nil
    @Published var injectorP4: [String: P4FileState] = [:]   // key = relativePath
    @Published var injectSummary = InjectSummary()
    @Published var filePatchRows: [FilePatchRow] = []
    private var allPatches: [FilePatch]? = nil
    @Published var updateStatus: UpdateStatus = .idle
    /// 用户点「稍后」收起过的新版本横幅版本号（仅本次运行有效）
    @Published var dismissedUpdateBannerVersion: String = ""
    /// 启动时静默检查失败的原因（不弹红字，仅用于排查/日志）
    @Published var lastSilentUpdateError: String = ""
    private var lastUpdateCheckAt: Date? = nil
    private var notifiedUpdateVersion: String = ""
    private static let backgroundUpdateInterval: TimeInterval = 3600 * 2  // 后台常驻每 2 小时静默心跳复查
    private static let revealUpdateInterval: TimeInterval = 1800          // 重新打开窗口距上次 ≥30 分钟静默复查
    @Published var snapshotSizes: SnapshotSizes = SnapshotSizes()
    @Published var lastSnapshotDeleteSummary: String = ""
    @Published var unityTmpSizes: UnityTmpSizes = UnityTmpSizes()
    @Published var lastUnityTmpDeleteSummary: String = ""

    @Published var activeSection: HelperNavSection = .overview
    @Published var activeSettingsTab: SettingsSection = .general
    var openTapdFloatHandler: (() -> Void)? = nil
    @Published var pendingOpenTapdFloat: Bool = false
    var openQagmFloatHandler: (() -> Void)? = nil
    @Published var pendingOpenQagmFloat: Bool = false
    var openPspFloatHandler: (() -> Void)? = nil
    @Published var pendingOpenPspFloat: Bool = false

    @Published var submitSelectedCL: String = ""
    @Published var submitDescDraft: String = ""
    @Published var submitExternalRefreshToken: Int = 0
    @Published var exporterSearchText: String = ""

    let submitLogStore = SubmitLogStore()
    let submitBridge = SubmitBridge()
    let tapdStore = TapdStore()
    let qagmStore = QagmStore()
    let pspStore = PspStore()
    let launcherStore = LauncherStore()
    private let agentEventWatcher = AgentEventWatcher()
    private var exporterExternalRefreshTask: Task<Void, Never>?
    @Published var exporterScan: ExporterScanResult? = nil
    @Published var exporterScanning: Bool = false
    @Published var exporterRunning: Bool = false
    @Published var exporterLastResult: ExporterRunResult? = nil
    @Published var exporterLastBinResult: ExporterBinToolsResult? = nil
    @Published var exporterError: String? = nil
    @Published var exporterCheckoutTarget: String = "auto"
    @Published var exporterCLDesc: String = "[config] table update"
    @Published var exporterSelectedSheetKeys: Set<String> = []

    let exporterLogStore = ExporterLogStore()
    @Published var lingshuTools: [LingshuToolRow] = []
    @Published var lingshuMessage: String = ""
    @Published var binToolsServiceState: BinToolsServiceState = .stopped
    private let binToolsService = BinToolsWatchService()

    @Published var unityMcpStatus: UnityMcpStatus? = nil
    @Published var unityMcpBusy: Bool = false
    @Published var unityMcpMessage: String = ""

    @Published private(set) var busy: Set<BusyKind> = []

    private var refreshTimer: Timer?
    private var injectorTick = 0

    var pathsDriftedFromRunningWatchdog: Bool {
        guard watchdogStatus.running, let cfg = watchdogRunningConfig else { return false }
        return cfg.project != unityProjectPath || cfg.editor != unityEditorBinary
    }

    var iconState: WatchdogIconState {
        if let evt = lastKillEvent, Date().timeIntervalSince(evt.date) < 60 {
            return .recentKill
        }
        return watchdogStatus.running ? .on : .off
    }

    init() {
        let d = UserDefaults.standard
        d.register(defaults: [
            DefaultsKey.p4Binary: "",
            DefaultsKey.p4Port: "",
            DefaultsKey.p4Client: "",
            DefaultsKey.p4User: "",
            DefaultsKey.unityProjectPath: "",
            DefaultsKey.unityEditorBinary: "",
            DefaultsKey.defaultChangelist: "",
            DefaultsKey.p4Password: "",
        ])
        self.p4Binary = d.string(forKey: DefaultsKey.p4Binary) ?? ""
        self.p4Port = d.string(forKey: DefaultsKey.p4Port) ?? ""
        self.p4Client = d.string(forKey: DefaultsKey.p4Client) ?? ""
        self.p4User = d.string(forKey: DefaultsKey.p4User) ?? ""
        self.unityProjectPath = d.string(forKey: DefaultsKey.unityProjectPath) ?? ""
        self.unityEditorBinary = d.string(forKey: DefaultsKey.unityEditorBinary) ?? ""
        self.defaultChangelist = d.string(forKey: DefaultsKey.defaultChangelist) ?? ""
        self.p4Password = d.string(forKey: DefaultsKey.p4Password) ?? ""
        // 旧版本曾自动将 /usr/local/bin/p4 写入偏好；当 App 已内置 p4 时平滑切回内置（留空表示自动使用内置）
        if P4Runtime.bundledBinaryPath() != nil, P4Runtime.systemCandidatePaths.contains(self.p4Binary) {
            self.p4Binary = ""
        }
        autoFillMissingSettings()
        upgradeRunningWatchdogIfNeeded()
        startBackgroundRefresh()
        // 启动时静默检查：失败不打扰（上次是 Keychain 里过期的 token 导致一开窗就挂红字）
        checkForUpdates(interactive: false)
        refreshSnapshotSizes()
        refreshLingshuTools()
        startAgentEventSync()
    }

    private func startAgentEventSync() {
        agentEventWatcher.start { [weak self] ev in
            Task { @MainActor [weak self] in
                self?.handleExternalAgentEvent(ev)
            }
        }
    }

    private func handleExternalAgentEvent(_ ev: AgentCliEvent) {
        let ws = resolvedWorkspaceRoot()
        switch ev.module.lowercased() {
        case "psp":
            pspStore.applyExternalAgentEvent(ev, workspace: ws)
        case "exporter":
            let rawMsg = (ev.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ts = ev.ts ?? ""
            let lvl = (ev.level ?? "INFO").uppercased()
            let tag = lvl == "OK" ? "[OK]" : (lvl == "FAIL" || lvl == "ERROR" ? "[FAIL]" : (lvl == "WARN" ? "[WARN]" : ""))
            let body = rawMsg.isEmpty ? "xyy-export \(ev.action)" : rawMsg
            let prefix = ts.isEmpty ? "[Agent]" : "[\(ts)] [Agent]"
            let line = tag.isEmpty || body.contains(tag) ? "\(prefix) \(body)" : "\(prefix) \(tag) \(body)"
            exporterLogStore.appendBatch([line], parseBuildTree: false)
            if ev.event == "result" || ev.event == "done" {
                exporterExternalRefreshTask?.cancel()
                exporterExternalRefreshTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.0))
                    guard !Task.isCancelled, let self else { return }
                    if !self.exporterRunning && !self.exporterScanning {
                        self.refreshExporterScan()
                    }
                }
            }
        case "submit":
            submitLogStore.applyExternalAgentEvent(ev)
            if ev.event == "result" || ev.event == "done" {
                submitExternalRefreshToken &+= 1
            }
        default:
            break
        }
    }

    func makeP4() -> P4Manager {
        P4Manager(p4Binary: p4Binary, p4Port: p4Port, p4Client: p4Client, p4User: p4User, p4Password: p4Password, cwd: unityProjectPath.isEmpty ? nil : unityProjectPath)
    }

    func makeInjector(channel: InjectorChannel = .innerSafe) -> UnityInjector {
        UnityInjector(channel: channel, unityProjectPath: unityProjectPath, p4: makeP4())
    }


    func activateWatchdog() {
        guard !busy.contains(.watchdog) else { return }
        watchdogLastError = ""
        guard !unityProjectPath.isEmpty, !unityEditorBinary.isEmpty else {
            watchdogLastError = "Unity project path or Unity editor binary not set"
            return
        }
        if !p4Port.isEmpty || !p4Client.isEmpty {
            let p4 = makeP4()
            let (_, p4Err) = p4.readEnv()
            if let p4Err {
                watchdogLastError = "P4 connection check failed: \(p4Err)"
                return
            }
        }
        busy.insert(.watchdog)
        let projectPath = unityProjectPath
        let editorBin = unityEditorBinary
        Task.detached(priority: .userInitiated) {
            let pre = Watchdog.status()
            let needsUpgrade = pre.running && Watchdog.isInstalledScriptOutdated(unityProjectPath: projectPath, unityEditorBinary: editorBin)
            var stopErr: String? = nil
            if needsUpgrade {
                let sr = Watchdog.stop()
                if !sr.ok {
                    stopErr = "stop old watchdog failed: \((sr.stderr.isEmpty ? sr.stdout : sr.stderr).trimmingCharacters(in: .whitespacesAndNewlines))"
                }
            }
            let shouldRender = !pre.running || needsUpgrade
            let renderErr: String? = !shouldRender ? nil : {
                do {
                    try Watchdog.renderScript(unityProjectPath: projectPath, unityEditorBinary: editorBin)
                    return nil
                } catch {
                    return "render script failed: \(error.localizedDescription)"
                }
            }()
            let startErr: String? = {
                guard stopErr == nil, renderErr == nil else { return nil }
                let r = Watchdog.start()
                if !r.ok && !r.stdout.contains("already running") {
                    return "start failed: \((r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines))"
                }
                return nil
            }()
            let status = Watchdog.status()
            let logTail = Watchdog.tailLog(lines: 80)
            let lastKill = Watchdog.parseLastKillEvent(from: logTail)
            let runningCfg = Watchdog.currentRunningConfig()
            await MainActor.run {
                if let stopErr {
                    self.watchdogLastError = stopErr
                } else if let renderErr {
                    self.watchdogLastError = renderErr
                } else if let startErr {
                    self.watchdogLastError = startErr
                }
                self.watchdogStatus = status
                self.watchdogLogTail = logTail
                self.lastKillEvent = lastKill
                self.watchdogRunningConfig = runningCfg
                self.busy.remove(.watchdog)
            }
        }
    }

    func upgradeRunningWatchdogIfNeeded() {
        let projectPath = unityProjectPath
        let editorBin = unityEditorBinary
        guard !projectPath.isEmpty, !editorBin.isEmpty else { return }
        Task.detached(priority: .utility) {
            let st = Watchdog.status()
            guard st.running, Watchdog.isInstalledScriptOutdated(unityProjectPath: projectPath, unityEditorBinary: editorBin) else {
                return
            }
            _ = Watchdog.stop()
            try? await Task.sleep(nanoseconds: 300_000_000)
            do {
                try Watchdog.renderScript(unityProjectPath: projectPath, unityEditorBinary: editorBin)
                _ = Watchdog.start()
            } catch {
                await MainActor.run {
                    self.watchdogLastError = "auto-upgrade watchdog failed: \(error.localizedDescription)"
                }
            }
            let newStatus = Watchdog.status()
            let logTail = Watchdog.tailLog(lines: 80)
            let runningCfg = Watchdog.currentRunningConfig()
            await MainActor.run {
                self.watchdogStatus = newStatus
                self.watchdogLogTail = logTail
                self.watchdogRunningConfig = runningCfg
            }
        }
    }

    func deactivateWatchdog() {
        guard !busy.contains(.watchdog) else { return }
        watchdogLastError = ""
        busy.insert(.watchdog)
        Task.detached(priority: .userInitiated) {
            let r = Watchdog.stop()
            let stopErr: String? = r.ok ? nil :
                "stop failed: \((r.stderr.isEmpty ? r.stdout : r.stderr).trimmingCharacters(in: .whitespacesAndNewlines))"
            let status = Watchdog.status()
            let logTail = Watchdog.tailLog(lines: 80)
            let lastKill = Watchdog.parseLastKillEvent(from: logTail)
            let runningCfg = Watchdog.currentRunningConfig()
            await MainActor.run {
                if let stopErr {
                    self.watchdogLastError = stopErr
                }
                self.watchdogStatus = status
                self.watchdogLogTail = logTail
                self.lastKillEvent = lastKill
                self.watchdogRunningConfig = runningCfg
                self.busy.remove(.watchdog)
            }
        }
    }

    private var isRefreshingWatchdog = false

    func refreshWatchdog(silent: Bool = false) {
        guard !isRefreshingWatchdog, !busy.contains(.watchdog) else { return }
        isRefreshingWatchdog = true
        if !silent { busy.insert(.watchdog) }
        Task.detached(priority: .userInitiated) {
            let s = Watchdog.status()
            let t = Watchdog.tailLog(lines: 80)
            let lastKill = Watchdog.parseLastKillEvent(from: t)
            let runningCfg = Watchdog.currentRunningConfig()
            await MainActor.run {
                if self.watchdogStatus != s { self.watchdogStatus = s }
                if self.watchdogLogTail != t { self.watchdogLogTail = t }
                if self.lastKillEvent != lastKill { self.lastKillEvent = lastKill }
                if self.watchdogRunningConfig != runningCfg { self.watchdogRunningConfig = runningCfg }
                self.isRefreshingWatchdog = false
                if !silent { self.busy.remove(.watchdog) }
            }
        }
    }

    func killUnityEditor() {
        Task.detached(priority: .userInitiated) {
            _ = KillTool.killEditor()
            try? await Task.sleep(nanoseconds: 800_000_000)
            await MainActor.run {
                self.refreshProcessList()
                self.refreshWatchdog()
            }
        }
    }

    func killUnityHub() {
        Task.detached(priority: .userInitiated) {
            _ = KillTool.killHub()
            await MainActor.run {
                self.refreshProcessList()
            }
        }
    }

    func refreshProcessList() {
        Task.detached(priority: .userInitiated) {
            let snap = UnityProcessScanner.scan()
            await MainActor.run {
                if snap != self.unityProcesses { self.unityProcesses = snap }
            }
        }
    }

    func createChangelist(description: String, selectAfterCreate: Bool = true) {
        guard !busy.contains(.p4) else { return }
        busy.insert(.p4)
        newChangelistError = nil
        let p4 = makeP4()
        Task.detached(priority: .userInitiated) {
            let (newId, createErr) = p4.createChangelist(description: description)
            if let createErr {
                await MainActor.run {
                    self.newChangelistError = createErr
                    self.busy.remove(.p4)
                }
                return
            }
            let (envR, envErr) = p4.readEnv()
            let cls: [P4Changelist]
            let listErr: String?
            if envErr == nil {
                let (list, err) = p4.listPendingChangelists(env: envR)
                cls = list
                listErr = err
            } else {
                cls = []
                listErr = envErr
            }
            await MainActor.run {
                self.p4Env = envR
                self.p4Error = listErr
                self.changelists = cls
                if selectAfterCreate, let newId {
                    self.defaultChangelist = newId
                }
                self.newChangelistError = nil
                self.busy.remove(.p4)
            }
        }
    }

    func refreshP4(forceClients: Bool = false) {
        guard !busy.contains(.p4) else { return }
        busy.insert(.p4)
        let p4 = makeP4()
        let needClients = forceClients
            || p4Clients.isEmpty
            || p4ClientsFetchedAt == nil
            || Date().timeIntervalSince(p4ClientsFetchedAt ?? .distantPast) > 60
        Task.detached(priority: .userInitiated) {
            let (envR, envErr) = p4.readEnv()
            let cls: [P4Changelist]
            let finalErr: String?
            var fetchedClients: [P4ClientInfo]? = nil
            var clientsErr: String? = nil
            if envErr == nil {
                let (list, listErr) = p4.listPendingChangelists(env: envR)
                cls = list
                finalErr = listErr
                if needClients {
                    let (cList, cErr) = p4.listClients(user: envR.user, currentHost: envR.host)
                    if cErr == nil { fetchedClients = cList } else { clientsErr = cErr }
                }
            } else {
                cls = []
                finalErr = envErr
            }
            let finalClients = fetchedClients
            let finalClientsErr = clientsErr
            await MainActor.run {
                self.p4Env = envR
                self.p4Error = finalErr
                self.changelists = cls
                if let finalClients {
                    self.p4Clients = finalClients
                    self.p4ClientsFetchedAt = Date()
                    self.p4ClientsError = nil
                } else if let finalClientsErr {
                    self.p4ClientsError = finalClientsErr
                }
                self.busy.remove(.p4)
            }
        }
    }

    func refreshP4Clients(force: Bool = true) {
        guard !p4ClientsLoading else { return }
        if !force, let at = p4ClientsFetchedAt, Date().timeIntervalSince(at) <= 60, !p4Clients.isEmpty {
            return
        }
        p4ClientsLoading = true
        p4ClientsError = nil
        let p4 = makeP4()
        let userHint = p4User.isEmpty ? p4Env.user : p4User
        let hostHint = p4Env.host
        Task.detached(priority: .userInitiated) {
            let (list, err) = p4.listClients(user: userHint, currentHost: hostHint)
            await MainActor.run {
                self.p4ClientsLoading = false
                if let err {
                    self.p4ClientsError = err
                } else {
                    self.p4Clients = list
                    self.p4ClientsFetchedAt = Date()
                    self.p4ClientsError = nil
                }
            }
        }
    }

    /// 用户点刷新时如果上一次比对还没回来，以前是直接 return —— 看起来就是"点了没反应"。
    /// 现在排一个"再来一次"，保证最后一次点击的结果一定会显示。
    private var injectorRefreshPending = false
    private var isRefreshingInjector = false

    /// - Parameter withP4: 同时向 P4 核实每个文件是否真的在 CL 里（用户点刷新、注入后、每 ~27 秒）。
    ///   以前只比文件哈希，CL 号直接显示设置里的值——CL 被删了照样显示"已同步 · CL xxx"。
    /// 补丁定义在 App 包里，运行期不会变，缓存一份即可。
    nonisolated static func loadPatches() -> [FilePatch] {
        if let all = patchCache { return all }
        let all = FilePatcher.loadAll()
        patchCache = all
        return all
    }

    private nonisolated(unsafe) static var patchCache: [FilePatch]? = nil

    func refreshInjector(withP4: Bool = true, silent: Bool = false) {
        if isRefreshingInjector || busy.contains(.injector) { injectorRefreshPending = true; return }
        isRefreshingInjector = true
        if !silent { busy.insert(.injector) }
        let inj = makeInjector(channel: .innerSafe)
        let p4 = makeP4()
        let project = unityProjectPath
        let previousP4 = injectorP4
        let previousErr = injectSummary.p4Error
        Task.detached(priority: .userInitiated) {
            let targets = inj.check()
            var states = previousP4
            var p4Err = previousErr
            if withP4, !project.isEmpty {
                let paths = targets.map { URL(fileURLWithPath: project).appendingPathComponent($0.relativePath).path }
                let (res, err) = p4.fileStates(paths)
                if let res {
                    states = [:]
                    for t in targets {
                        let full = URL(fileURLWithPath: project).appendingPathComponent(t.relativePath).path
                        states[t.relativePath] = res[full] ?? .untracked
                    }
                    p4Err = nil
                } else {
                    states = [:]
                    p4Err = err ?? "P4 查询失败"
                }
            }
            var summary = AppState.summarize(targets: targets, p4: states, p4Error: p4Err)
            // 工程自有文件的局部补丁（例如 Perforce 工具的 macOS 兼容）
            let patches = AppState.loadPatches()
            var rows: [FilePatchRow] = []
            for patch in patches {
                let st = FilePatcher.status(of: patch, projectPath: project)
                rows.append(FilePatchRow(patch: patch, status: st))
                if st.isPending { summary.patchesPending += 1 }
                if case .conflict(let why) = st { summary.patchProblems.append("\(patch.basename)：\(why)") }
            }
            await MainActor.run {
                var changed = false
                if self.filePatchRows != rows { self.filePatchRows = rows; changed = true }
                if self.injectorTargets != targets { self.injectorTargets = targets; changed = true }
                if self.injectorP4 != states { self.injectorP4 = states; changed = true }
                if self.injectSummary != summary { self.injectSummary = summary; changed = true }
                if !silent || withP4 || changed {
                    self.injectorCheckedAt = Date()
                }
                // 设置里记的 CL 跟着现实走：文件都在某个 CL 里时，以那个为准
                if let real = summary.openedCL, real != "default", real != self.defaultChangelist {
                    self.defaultChangelist = real
                }
                self.isRefreshingInjector = false
                if !silent { self.busy.remove(.injector) }
                if self.injectorRefreshPending {
                    self.injectorRefreshPending = false
                    self.refreshInjector()
                }
            }
        }
    }

    nonisolated static func summarize(targets: [InjectorTarget], p4: [String: P4FileState], p4Error: String?) -> InjectSummary {
        var s = InjectSummary()
        s.contentOK = !targets.isEmpty && targets.allSatisfy { $0.status == .inSync }
        s.p4Error = p4Error
        s.p4Known = p4Error == nil && !p4.isEmpty
        guard s.p4Known else { return s }
        var cls = Set<String>()
        for t in targets {
            switch p4[t.relativePath] ?? .unknown {
            case .opened(let change, _): cls.insert(change)
            case .tracked: break                         // 已经在 depot 里，同步不会删
            case .untracked, .unknown: s.notInP4.append(t.basename)
            }
        }
        if cls.count == 1 { s.openedCL = cls.first }
        else if cls.count > 1 { s.mixedCLs = cls.sorted() }
        else if s.notInP4.isEmpty { s.openedCL = "depot" }   // 全部已提交进 depot（别人提交过）
        return s
    }

    func applyInnerSafe() {
        guard !busy.contains(.apply) else { return }
        busy.insert(.apply)
        let inj = makeInjector(channel: .innerSafe)
        let p4 = makeP4()
        let current = defaultChangelist
        let project = unityProjectPath
        Task.detached(priority: .userInitiated) {
            // 同事第一次用时没有现成 CL：找一个描述含「Mac 适配」的 pending CL，没有就建一个。
            // 用户已手动选了 CL 就尊重用户选择。
            var cl = current
            var clNote: String? = nil
            // 设置里的 CL 可能早已被删除/提交（例如之前的 203484），往里 add 会失败——先核实
            if !cl.isEmpty, p4.isPendingChangelist(cl) == false {
                clNote = "CL \(cl) 已不存在，改用其它 CL"
                cl = ""
            }
            if cl.isEmpty {
                let (env, envErr) = p4.readEnv()
                if envErr == nil {
                    let (list, _) = p4.listPendingChangelists(env: env)
                    if let mac = list.first(where: { $0.isMacAdaptation }) {
                        cl = mac.id
                        clNote = (clNote.map { $0 + "；" } ?? "") + "使用已有 CL \(mac.id)"
                    } else {
                        let (newId, err) = p4.createChangelist(description: "[Mac 适配] XYY_Mac_Helper 注入（只 checkout，不提交）")
                        if let newId { cl = newId; clNote = (clNote.map { $0 + "；" } ?? "") + "新建 CL \(newId)" }
                        else if let err { clNote = "建 CL 失败：\(err)" }
                    }
                }
            }
            let picked = cl
            let note = clNote
            if !picked.isEmpty && picked != current {
                await MainActor.run { self.defaultChangelist = picked; self.refreshP4() }
            }
            var results = inj.apply(changelist: picked)

            // 工程自有文件的局部补丁（Perforce 工具的 macOS 兼容等）。
            // 与注入文件一起放进同一个 CL：只 checkout，不提交。
            for patch in AppState.loadPatches() {
                results.append(FilePatcher.apply(patch, projectPath: project, p4: p4, changelist: picked))
            }

            if let note {
                results.insert(InjectorResult(basename: "(CL)", action: note, ok: !note.contains("失败")), at: 0)
            }
            await MainActor.run {
                self.lastApplyResults = results
                self.busy.remove(.apply)
                self.refreshInjector(withP4: true)   // 注入后立刻向 P4 核实，而不是只看本地哈希
            }
        }
    }

    private var isUpdateBusy: Bool {
        switch updateStatus {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    /// 后台定时心跳 / 窗口唤起时按最小间隔静默复查更新
    func checkForUpdatesIfStale(minInterval: TimeInterval) {
        guard !isUpdateBusy else { return }
        if let last = lastUpdateCheckAt, Date().timeIntervalSince(last) < minInterval { return }
        checkForUpdates(interactive: false)
    }

    /// - Parameter interactive: 用户主动点的才把失败显示成错误；
    ///   启动/后台心跳检查失败就安静地维持原状，别让人以为 App 坏了，也不闪烁已显示的横幅。
    func checkForUpdates(interactive: Bool = true) {
        guard !isUpdateBusy else { return }
        let prevStatus = updateStatus
        lastUpdateCheckAt = Date()
        if interactive {
            updateStatus = .checking
        } else if case .available = prevStatus {
            // 已经提示有更新时静默复查不切回 .checking，避免顶部横幅闪烁
        } else {
            updateStatus = .checking
        }
        Task.detached(priority: .background) {
            let result = await Updater.check()
            await MainActor.run {
                if let err = result.error {
                    if interactive {
                        self.updateStatus = .error(err)
                    } else {
                        self.lastSilentUpdateError = err
                        if case .available = prevStatus {
                            self.updateStatus = prevStatus
                        } else {
                            self.updateStatus = .idle
                        }
                    }
                } else if result.hasUpdate, let url = result.downloadURL, !url.isEmpty {
                    self.updateStatus = .available(version: result.latestVersion, url: url)
                    if self.notifiedUpdateVersion != result.latestVersion {
                        self.notifiedUpdateVersion = result.latestVersion
                        Updater.notifyUpdateAvailable(version: result.latestVersion)
                    }
                } else if result.hasUpdate {
                    self.updateStatus = .error("Update \(result.latestVersion) found but download URL is missing")
                } else {
                    self.updateStatus = .upToDate
                }
            }
        }
    }

    func downloadAndInstallUpdate(version: String, url: String) {
        if case .downloading = updateStatus { return }
        if case .installing = updateStatus { return }
        updateStatus = .downloading(progress: "0%")
        Task.detached(priority: .userInitiated) {
            let err = await Updater.download(version: version, url: url)
            await MainActor.run {
                if let err = err {
                    self.updateStatus = .error(err)
                    return
                }
                self.updateStatus = .downloaded(version: version)
                let installErr = Updater.install(version: version)
                if let installErr = installErr {
                    self.updateStatus = .error(installErr)
                } else {
                    self.updateStatus = .installing
                    NSApplication.shared.terminate(nil)
                }
            }
        }
    }

    func refreshSnapshotSizes() {
        Task.detached(priority: .userInitiated) {
            let sizes = SnapshotManager.computeSizes()
            await MainActor.run {
                self.snapshotSizes = sizes
            }
        }
    }

    func deleteAllSnapshots() {
        runDelete { SnapshotManager.deleteAll() }
    }

    func deleteSnapshotsOlderThan7Days() {
        runDelete { SnapshotManager.deleteOlderThan(days: 7) }
    }

    func deleteSnapshotsOlderThan3Days() {
        runDelete { SnapshotManager.deleteOlderThan(days: 3) }
    }

    func refreshUnityTmpSizes() {
        Task.detached(priority: .userInitiated) {
            let sizes = UnityTmpCleaner.computeSizes()
            await MainActor.run {
                self.unityTmpSizes = sizes
            }
        }
    }

    func cleanUnityTmpFiles() {
        Task.detached(priority: .userInitiated) {
            let result = UnityTmpCleaner.clean()
            let sizes = UnityTmpCleaner.computeSizes()
            await MainActor.run {
                let mb = Double(result.freedBytes) / 1024 / 1024
                if let err = result.error {
                    self.lastUnityTmpDeleteSummary = "删除 \(result.deletedCount) 个文件（\(String(format: "%.1f", mb)) MB）；最后一个错误：\(err)"
                } else {
                    self.lastUnityTmpDeleteSummary = "删除 \(result.deletedCount) 个文件，释放 \(String(format: "%.1f", mb)) MB"
                }
                self.unityTmpSizes = sizes
            }
        }
    }

    private func runDelete(_ op: @escaping () -> SnapshotDeleteResult) {
        Task.detached(priority: .userInitiated) {
            let result = op()
            let sizes = SnapshotManager.computeSizes()
            await MainActor.run {
                let mb = Double(result.freedBytes) / 1024 / 1024
                if let err = result.error {
                    self.lastSnapshotDeleteSummary = "删除 \(result.deletedCount) 个文件（\(String(format: "%.1f", mb)) MB）；最后一个错误：\(err)"
                } else {
                    self.lastSnapshotDeleteSummary = "删除 \(result.deletedCount) 个文件，释放 \(String(format: "%.1f", mb)) MB"
                }
                self.snapshotSizes = sizes
            }
        }
    }

    func startBackgroundRefresh() {
        guard refreshTimer == nil else { return }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.injectorTick += 1
                let hasVisibleWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeKey }
                if hasVisibleWindow {
                    self.refreshWatchdog(silent: true)
                    self.refreshProcessList()
                    // 工程文件会在 App 之外变化（p4 sync / clean / revert），每 ~9 秒重新比对一次注入状态
                    if self.injectorTick % 3 == 0 {
                        self.refreshInjector(withP4: self.injectorTick % 9 == 0, silent: true)
                        self.refreshLingshuTools()
                    }
                } else {
                    // 窗口关到菜单栏后每 ~9 秒同步更新 Watchdog 与 Unity 进程状态，确保菜单栏图标与结束按钮始终实时
                    if self.injectorTick % 3 == 0 {
                        self.refreshWatchdog(silent: true)
                        self.refreshProcessList()
                    }
                }
                // 更新心跳：无论窗口是否展开，定期（每 2 小时）静默检查 GitHub 新版本并推通知/横幅
                if self.injectorTick % 60 == 0 {
                    self.checkForUpdatesIfStale(minInterval: Self.backgroundUpdateInterval)
                }
            }
        }
    }

    func refreshOnReveal() {
        refreshWatchdog(silent: true)
        refreshProcessList()
        refreshInjector(withP4: true, silent: true)
        refreshLingshuTools()
        refreshUnityMcp(silent: true)
        checkForUpdatesIfStale(minInterval: Self.revealUpdateInterval)
    }

    func stopBackgroundRefresh() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }
    /// 新同事第一次打开：p4 / 工程 / Unity 路径都是空的。能探测的先填上，只填空字段。
    func autoFillMissingSettings() {
        let hasBundledP4 = P4Runtime.bundledBinaryPath() != nil
        let needs = (!hasBundledP4 && p4Binary.isEmpty) || p4Port.isEmpty || p4Client.isEmpty || unityProjectPath.isEmpty || unityEditorBinary.isEmpty
        guard needs else { return }
        let cur = (p4Binary, p4Port, p4Client, p4User, unityProjectPath, unityEditorBinary)
        Task.detached(priority: .utility) {
            var bin = cur.0, port = cur.1, client = cur.2, user = cur.3, project = cur.4, editor = cur.5
            let probeBin = P4Runtime.resolveBinary(configured: bin)
            if !hasBundledP4, bin.isEmpty, let b = AutoDetect.p4Binary() { bin = b }
            if FileManager.default.isExecutableFile(atPath: probeBin), port.isEmpty || client.isEmpty || user.isEmpty {
                let s = AutoDetect.p4Settings(binary: probeBin)
                if port.isEmpty, let v = s.port { port = v }
                if client.isEmpty, let v = s.client { client = v }
                if user.isEmpty, let v = s.user { user = v }
            }
            if project.isEmpty, FileManager.default.isExecutableFile(atPath: probeBin),
               let p = AutoDetect.unityProject(binary: probeBin, port: port, client: client, user: user) { project = p }
            if editor.isEmpty, !project.isEmpty, let e = AutoDetect.unityEditor(forProject: project) { editor = e }
            let r = (bin, port, client, user, project, editor)
            await MainActor.run {
                if !hasBundledP4, self.p4Binary.isEmpty { self.p4Binary = r.0 }
                if self.p4Port.isEmpty { self.p4Port = r.1 }
                if self.p4Client.isEmpty { self.p4Client = r.2 }
                if self.p4User.isEmpty { self.p4User = r.3 }
                if self.unityProjectPath.isEmpty { self.unityProjectPath = r.4 }
                if self.unityEditorBinary.isEmpty { self.unityEditorBinary = r.5 }
                self.refreshInjector()
            }
        }
    }

    // MARK: - 灵枢导表台动作

    func refreshExporterScan() {
        guard !exporterScanning else { return }
        exporterScanning = true
        exporterError = nil
        let project = unityProjectPath
        Task {
            do {
                let res = try await ExporterBridge.scan(unityProjectPath: project)
                self.exporterScan = res
                self.exporterScanning = false
            } catch {
                self.exporterError = error.localizedDescription
                self.exporterScanning = false
            }
        }
    }

    func runExporterForSelectedSheets(checkoutCL: String?, clDesc: String, ignoreStale: Bool) {
        guard !exporterRunning, !exporterSelectedSheetKeys.isEmpty else { return }
        var grouped: [String: [String]] = [:]
        for key in exporterSelectedSheetKeys {
            let parts = key.components(separatedBy: "||")
            guard parts.count == 2 else { continue }
            grouped[parts[0], default: []].append(parts[1])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: grouped, options: []),
              let jsonStr = String(data: data, encoding: .utf8) else { return }
        exporterRunning = true
        exporterError = nil
        exporterLastResult = nil
        exporterLastBinResult = nil
        let actionLabel = checkoutCL == nil ? "仅导出" : "导出并 Checkout"
        exporterLogStore.beginRun(initialMessage: "[开始] \(actionLabel) · \(grouped.count) 个大表 / \(exporterSelectedSheetKeys.count) 个 Sheet...")
        var args = ["run-pipeline", "--tables-json", jsonStr, "--stream", "--json"]
        if binToolsServiceState.isActive {
            args.append("--skip-bintools")
        }
        if let cl = checkoutCL, !cl.isEmpty {
            args.append(contentsOf: ["--checkout-cl", cl, "--cl-desc", clDesc.isEmpty ? "[config] table update" : clDesc])
        }
        if ignoreStale { args.append("--ignore-stale") }
        executeExporter(args: args)
    }

    func runBinToolsOnly() {
        guard !exporterRunning else { return }
        exporterRunning = true
        exporterError = nil
        exporterLastResult = nil
        exporterLastBinResult = nil
        exporterLogStore.beginRun(initialMessage: "[开始] 运行 macOS 原生 BinCmd 生成客户端 data.bytes 与服务端 .svrbin...")
        executeExporter(args: ["run-bintools", "--stream", "--json"])
    }

    private func executeExporter(args: [String]) {
        let project = unityProjectPath
        Task {
            do {
                let (rc, runRes, binRes) = try await ExporterBridge.runCommand(
                    unityProjectPath: project,
                    subcommandArgs: args,
                    onLog: { line in
                        self.exporterLogStore.appendBatch([line], parseBuildTree: false)
                    }
                )
                self.exporterLastResult = runRes
                self.exporterLastBinResult = binRes
                self.exporterLogStore.applyRunResult(runRes: runRes, binRes: binRes)
                if let err = runRes?.fatal_errors.first ?? binRes?.fatal_errors.first {
                    self.exporterError = err
                } else if rc != 0 && self.exporterError == nil {
                    self.exporterError = "导表过程发现校验错误或阻断（退出码 \(rc)），请查看下方诊断。"
                }
                self.exporterRunning = false
                self.refreshExporterScan()
            } catch {
                self.exporterError = error.localizedDescription
                self.exporterRunning = false
            }
        }
    }

    // MARK: - 灵枢工具台 + BinTools 常驻服务

    func resolvedWorkspaceRoot() -> String {
        ExporterBridge.workspaceRoot(from: unityProjectPath) ?? ""
    }

    func refreshLingshuTools() {
        let ws = resolvedWorkspaceRoot()
        Task.detached(priority: .utility) {
            let rows = CrossOverWine.snapshotRows(workspaceRoot: ws)
            await MainActor.run {
                if self.lingshuTools != rows {
                    self.lingshuTools = rows
                }
            }
        }
    }

    func launchLingshuTool(_ spec: LingshuToolSpec) {
        let ws = resolvedWorkspaceRoot()
        if let err = CrossOverWine.launch(spec, workspaceRoot: ws) {
            lingshuMessage = err
        } else {
            lingshuMessage = "已拉起 \(spec.title)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.refreshLingshuTools()
            }
        }
    }

    func stopLingshuTool(_ spec: LingshuToolSpec) {
        Task.detached(priority: .userInitiated) {
            CrossOverWine.stop(spec)
            await MainActor.run {
                self.lingshuMessage = "已关闭 \(spec.title)"
                self.refreshLingshuTools()
            }
        }
    }

    func startBinToolsService() {
        guard !binToolsServiceState.isActive else { return }
        binToolsServiceState = .starting
        let ws = resolvedWorkspaceRoot()
        exporterLogStore.beginRun(initialMessage: "[服务] 准备开启 BinTools 自动监听...")
        binToolsService.start(
            workspaceRoot: ws,
            onBatch: { lines in
                Task { @MainActor in
                    self.exporterLogStore.appendBatch(lines, parseBuildTree: true)
                    if lines.contains("[WATCH_BUILD_DONE]") {
                        self.refreshExporterScan()
                    }
                }
            },
            onState: { st in
                Task { @MainActor in
                    self.binToolsServiceState = st
                }
            }
        )
    }

    func stopBinToolsService() {
        binToolsService.stop()
        binToolsServiceState = .stopped
    }

    func triggerBinToolsServiceRun() {
        binToolsService.triggerRun()
    }

    // MARK: - Unity MCP 桥接与多目标部署

    private var isRefreshingUnityMcp = false

    func refreshUnityMcp(silent: Bool = false) {
        guard !isRefreshingUnityMcp else { return }
        isRefreshingUnityMcp = true
        let ws = resolvedWorkspaceRoot()
        let project = unityProjectPath
        Task {
            defer { self.isRefreshingUnityMcp = false }
            do {
                let st = try await UnityMcpBridge.status(workspace: ws, unityProject: project)
                if self.unityMcpStatus != st {
                    self.unityMcpStatus = st
                }
            } catch {
                if !silent {
                    self.unityMcpMessage = error.localizedDescription
                }
            }
        }
    }

    func ensureUnityMcp(targets: [String] = []) {
        guard !unityMcpBusy else { return }
        unityMcpBusy = true
        unityMcpMessage = "正在开启自连并拉起 Unity MCP…"
        let ws = resolvedWorkspaceRoot()
        let project = unityProjectPath
        Task {
            defer { self.unityMcpBusy = false }
            do {
                let st = try await UnityMcpBridge.ensure(workspace: ws, unityProject: project, targets: targets)
                self.unityMcpStatus = st
                self.unityMcpMessage = st.message ?? (st.editor_connected ? "Unity MCP 已就绪" : "McpServer 已启动")
            } catch {
                self.unityMcpMessage = error.localizedDescription
                self.refreshUnityMcp(silent: true)
            }
        }
    }

    func deployUnityMcp(targets: [String]) {
        guard !unityMcpBusy, !targets.isEmpty else { return }
        unityMcpBusy = true
        let ws = resolvedWorkspaceRoot()
        let project = unityProjectPath
        Task {
            defer { self.unityMcpBusy = false }
            do {
                let res = try await UnityMcpBridge.deploy(workspace: ws, unityProject: project, targets: targets)
                self.unityMcpMessage = res.message ?? "部署完成"
            } catch {
                self.unityMcpMessage = error.localizedDescription
            }
            self.refreshUnityMcp(silent: true)
        }
    }

    func stopUnityMcp() {
        guard !unityMcpBusy else { return }
        unityMcpBusy = true
        let ws = resolvedWorkspaceRoot()
        let project = unityProjectPath
        Task {
            defer { self.unityMcpBusy = false }
            do {
                let res = try await UnityMcpBridge.stop(workspace: ws, unityProject: project)
                self.unityMcpMessage = res.message ?? "已停止"
            } catch {
                self.unityMcpMessage = error.localizedDescription
            }
            self.refreshUnityMcp(silent: true)
        }
    }

}
