import SwiftUI
import AppKit
import UniformTypeIdentifiers

private enum LauncherBuildFilter: String, CaseIterable, Identifiable, Hashable {
    case all, release, dev
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "全部"
        case .release: return "Release"
        case .dev: return "Dev"
        }
    }
}

private enum LauncherEngineOption: String, CaseIterable, Identifiable, Hashable {
    case crossover, wine
    var id: String { rawValue }
    var label: String {
        switch self {
        case .crossover: return "CrossOver"
        case .wine: return "Wine + D3DMetal"
        }
    }
}

/// 打包版客户端（QAGM HTTP 分发 + CrossOver 高性能跑测）精简原生工作台
struct LauncherView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: LauncherStore

    @State private var revSearch: String = ""
    @State private var buildFilter: LauncherBuildFilter = .all
    @State private var showAdvancedPerf: Bool = false
    @State private var showPlayerLogSheet: Bool = false
    @State private var showWineAgentSheet: Bool = false
    @State private var copiedWinePrompt: Bool = false
    @State private var logDrawerHeight: CGFloat = 170
    @State private var logDragStartHeight: CGFloat? = nil
    @State private var showFixConfirm: Bool = false
    @State private var showPurgeConfirm: Bool = false
    @State private var pendingDeleteWinBuild: LauncherLocalBuildItem? = nil
    @State private var showMacPurgeConfirm: Bool = false
    @State private var showStopLocalBuildConfirm: Bool = false
    @State private var visitedModes: Set<LauncherPlatformMode> = []
    @State private var initializedModes: Set<LauncherPlatformMode> = []

    private var workspaceRoot: String {
        let p = state.unityProjectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return "" }
        if p.hasSuffix("/client/unity") {
            return String(p.dropLast("/client/unity".count))
        }
        return p
    }

    private var latestRevision: String {
        store.revisions.first?.revision ?? ""
    }

    /// 智能合并「拉取 / 更新 / 切换版本」的目标版本号与文案，彻底消除重复拉取按钮
    private var primarySyncTarget: (revision: String, label: String, icon: String) {
        let sel = store.selectedRevision
        let local = store.currentLocalRevision
        let latest = latestRevision
        if !store.isInstalled {
            let rev = sel.isEmpty ? latest : sel
            return (rev, rev.isEmpty ? "拉取打包版" : "拉取 r\(rev)", "arrow.down.circle")
        }
        if !sel.isEmpty && sel != local {
            let selNum = Int(sel) ?? 0
            let locNum = Int(local) ?? 0
            let verb = selNum > locNum ? "更新至" : "切换至"
            return (sel, "\(verb) r\(sel)", "arrow.down.circle")
        }
        if !latest.isEmpty && latest != local {
            return (latest, "更新至最新 r\(latest)", "arrow.down.circle")
        }
        return (sel, "已是最新", "checkmark.circle")
    }

    private var isUpToDate: Bool {
        store.isInstalled && !latestRevision.isEmpty && store.currentLocalRevision == latestRevision
            && (store.selectedRevision.isEmpty || store.selectedRevision == store.currentLocalRevision)
    }

    private var headerSubtitle: String {
        if store.platformMode == .macLocalBuild {
            let lb = store.localBuild
            var parts: [String] = []
            if lb.isBuilding {
                let pidStr = lb.status?.active_build.pid.map { "PID \($0)" } ?? "运行中"
                parts.append("构建进行中 (\(pidStr) · \(lb.activePhaseEnum.title))")
                parts.append(lb.effectiveThermalProfile.shortLabel)
            } else if let cl = lb.status?.current_cl, !cl.isEmpty {
                parts.append("就绪 · P4 CL\(cl)")
                if let vol = lb.status?.volume {
                    parts.append("可用 \(LocalBuildStore.formatBytes(vol.available_bytes))")
                }
            } else {
                parts.append("外置增量打包工作区 · 磁盘容量与实时进度监控")
            }
            if store.lanHostRunning {
                parts.append("内网分享中 (:\(store.lanHostPortActual))")
            }
            return parts.joined(separator: " · ")
        }
        if store.platformMode == .macNative {
            var parts: [String] = []
            if let sel = store.selectedMacApp {
                if sel.running {
                    let pids = sel.running_pids.map(String.init).joined(separator: ",")
                    parts.append("运行中 \(sel.package_name) (PID \(pids))")
                } else {
                    parts.append("当前 \(sel.package_name) · 本地共 \(store.installedMacApps.count) 个 .app")
                }
            } else {
                let builtCount = store.localBuild.status?.artifacts.count ?? 0
                parts.append(builtCount > 0 ? "安装目录暂无 .app（本地构建区已有 \(builtCount) 个可部署）" : "当前安装目录暂无 .app")
            }
            return parts.joined(separator: " · ")
        }
        guard let st = store.status else {
            return "QAGM HTTP 智能区间拉取 · CrossOver 高性能档位"
        }
        var parts: [String] = []
        let localBuilds = store.localWinBuilds
        if store.isGameRunning {
            let pids = st.running_pids.map(String.init).joined(separator: ",")
            parts.append("运行中 (PID \(pids))")
        } else if store.isInstalled {
            let clVal = (st.local.cl ?? localBuilds.first(where: \.is_active)?.cl ?? "")
            let clTag = clVal.isEmpty ? "" : " · CL\(clVal)"
            let curTag = "本地 \(st.branch) r\(st.local.revision.isEmpty ? "?" : st.local.revision)\(clTag)"
            parts.append(localBuilds.count > 1 ? "\(curTag)（共 \(localBuilds.count) 个本地包）" : curTag)
        } else if !localBuilds.isEmpty {
            let first = localBuilds[0]
            parts.append("本地已有 \(localBuilds.count) 个包（\(first.shortTitle)）· 当前分支 \(st.branch) 未装")
        } else {
            parts.append("本地未安装")
        }
        if !latestRevision.isEmpty {
            parts.append(store.currentLocalRevision == latestRevision && store.isInstalled ? "已是最新" : "远端最新 r\(latestRevision)")
        }
        parts.append(store.activeEngineLabel)
        return parts.joined(separator: " · ")
    }

    private var filteredRevisions: [LauncherRevisionItem] {
        let q = revSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.revisions.filter { item in
            if buildFilter == .dev && !item.isDev { return false }
            if buildFilter == .release && !item.isRelease { return false }
            if q.isEmpty { return true }
            return item.revision.contains(q)
                || (item.changelist ?? "").lowercased().contains(q)
                || item.message.lowercased().contains(q)
                || item.date.lowercased().contains(q)
        }
    }

    private var displayStoragePath: String {
        let p = store.storageRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if p.isEmpty { return "~/Games/XYY_Client_Builds" }
        if p.hasPrefix(home) { return "~" + p.dropFirst(home.count) }
        return p
    }

    var body: some View {
        VStack(spacing: 0) {
            HIGPageHeader(
                title: "打包版客户端",
                subtitle: headerSubtitle,
                icon: "play.desktopcomputer",
                iconColor: .purple
            ) {
                switch store.platformMode {
                case .macLocalBuild:
                    localBuildHeaderTrailing
                case .macNative:
                    macHeaderTrailing
                case .windowsWine:
                    windowsHeaderTrailing
                }
            }

            // 平台模式切换条（Mac 本地构建 vs Mac 原生 .app vs Windows CrossOver/Wine）
            HStack(spacing: 10) {
                HIGSegmentBar(
                    items: LauncherPlatformMode.allCases,
                    selection: $store.platformMode,
                    title: { $0.label }
                )
                if store.platformMode == .macLocalBuild {
                    Text("独立外置工作区增量构建、负载降噪（默认静音能效核）、缓存防误删清理")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if store.platformMode == .macNative {
                    Text("只负责从局域网拉取或接收本地构建包，多版本共存、选包启动与日志排查")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            .background(Theme.headerBackground.opacity(0.6))
            Divider()

            if let msg = store.noticeMessage {
                HStack(spacing: 8) {
                    Image(systemName: store.noticeIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(store.noticeIsError ? Color.orange : Color.green)
                    Text(msg)
                        .font(.system(size: 11.5))
                        .lineLimit(2)
                    Spacer()
                    Button {
                        store.noticeMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(HIGIconButtonStyle())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background((store.noticeIsError ? Color.orange : Color.green).opacity(0.10))
                Divider()
            }

            if store.platformMode == .windowsWine {
                environmentAlerts
            }

            ZStack {
                if visitedModes.contains(.macLocalBuild) || store.platformMode == .macLocalBuild {
                    let isActive = (store.platformMode == .macLocalBuild)
                    ScrollView {
                        LocalBuildView(store: store.localBuild, launcherStore: store)
                            .padding(Theme.Metric.windowPad)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
                    .zIndex(isActive ? 1 : 0)
                }

                if visitedModes.contains(.macNative) || store.platformMode == .macNative {
                    let isActive = (store.platformMode == .macNative)
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Metric.gap) {
                            if (store.isRunningTask && !store.currentTaskTitle.contains("启动")) || store.lanHostStarting {
                                syncProgressBanner
                            }
                            macInstalledListCard
                            macPullCard
                            MacPlayerConsoleCard()
                        }
                        .padding(Theme.Metric.windowPad)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
                    .zIndex(isActive ? 1 : 0)
                }

                if visitedModes.contains(.windowsWine) || store.platformMode == .windowsWine {
                    let isActive = (store.platformMode == .windowsWine)
                    ScrollView {
                        VStack(spacing: Theme.Metric.gap) {
                            if store.isRunningTask && !store.currentTaskTitle.contains("启动") {
                                syncProgressBanner
                            }
                            HStack(alignment: .top, spacing: Theme.Metric.gap) {
                                VStack(spacing: Theme.Metric.gap) {
                                    windowsLocalBuildsCard
                                    versionCard
                                }
                                .frame(maxWidth: .infinity)
                                crossoverCard
                                    .frame(width: 320)
                            }
                        }
                        .padding(Theme.Metric.windowPad)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
                    .zIndex(isActive ? 1 : 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if store.platformMode != .macLocalBuild {
                if store.showLogDrawer {
                    logDrawer
                } else {
                    collapsedLogBar
                }
            }
        }
        .background(Theme.canvasBackground)
        .onAppear {
            activateModeIfNeeded(store.platformMode)
        }
        .onChange(of: store.platformMode) { _, newMode in
            activateModeIfNeeded(newMode)
        }
        .sheet(isPresented: $showPlayerLogSheet) {
            playerLogSheet
        }
        .sheet(isPresented: $showWineAgentSheet) {
            wineAgentInstallSheet
        }
        .alert("确认校验并修复本地打包目录？", isPresented: $showFixConfirm) {
            Button("取消", role: .cancel) {}
            Button("校验并修复", role: .destructive) {
                Task { await store.syncBuild(workspace: workspaceRoot, revision: store.selectedRevision, fix: true) }
            }
        } message: {
            Text("将逐文件校验 SHA-256，仅对缺失或损坏的文件通过 HTTP Range 精确补齐（无需重下整个 20 GB 包体）。")
        }
        .alert("确认清空当前已拉取的打包版？", isPresented: $showPurgeConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空并释放空间", role: .destructive) {
                Task { await store.purgeBuild(workspace: workspaceRoot) }
            }
        } message: {
            Text("将删除 \(store.status?.local.repo_dir ?? "当前分支打包目录") 下的全部已拉取包体和临时缓存以释放硬盘空间。不影响 CrossOver 容器、游戏存档与 P4 源码工作区。")
        }
        .alert(
            "确认删除此本地打包版？",
            isPresented: Binding(
                get: { pendingDeleteWinBuild != nil },
                set: { if !$0 { pendingDeleteWinBuild = nil } }
            ),
            presenting: pendingDeleteWinBuild
        ) { item in
            Button("取消", role: .cancel) { pendingDeleteWinBuild = nil }
            Button("删除并释放空间", role: .destructive) {
                let target = item
                pendingDeleteWinBuild = nil
                Task {
                    await store.purgeBuild(
                        workspace: workspaceRoot,
                        targetRepoDir: target.repo_dir,
                        targetLabel: target.dir_name
                    )
                }
            }
        } message: { item in
            Text("将永久删除 \(item.dir_name)（\(ByteCountFormatter.string(fromByteCount: item.size_bytes, countStyle: .file))，路径：\(item.repo_dir)），不影响其他分支包体、CrossOver 容器与 P4 源码工作区。")
        }
        .alert("确认删除此 Mac 原生版本？", isPresented: $showMacPurgeConfirm) {
            Button("取消", role: .cancel) {}
            Button("删除并释放空间", role: .destructive) {
                Task { await store.purgeMacApp() }
            }
        } message: {
            Text("将删除 \(store.selectedMacApp?.package_name ?? store.macStatus?.installed_app_path ?? store.displayMacInstallDir) 对应的 .app 文件与缓存，不影响其他版本。")
        }
        .alert("确认中止正在运行的 Mac 构建？", isPresented: $showStopLocalBuildConfirm) {
            Button("取消", role: .cancel) {}
            Button("中止构建", role: .destructive) {
                Task { await store.localBuild.stopBuild(shareAppPath: store.macShareAppPath) }
            }
        } message: {
            let pidText = store.localBuild.status?.active_build.pid.map { "PID \($0)" } ?? "当前构建"
            Text("将向 \(pidText) 及其子进程发送中止信号（SIGTERM）。已完成的增量 Library 缓存仍会保留。")
        }
    }

    private func activateModeIfNeeded(_ mode: LauncherPlatformMode) {
        visitedModes.insert(mode)
        // 仅在首次进入某模式时初始化拉取；切换离开再返回时保持静默常驻，不重复刷新
        if mode == .macLocalBuild || store.localBuild.isBuilding {
            store.localBuild.setActivePage(true, shareAppPath: store.macShareAppPath)
        }
        guard !initializedModes.contains(mode) else { return }
        initializedModes.insert(mode)
        Task {
            if mode == .macLocalBuild {
                await store.localBuild.refreshStatus(shareAppPath: store.macShareAppPath, userTriggered: false)
            } else if mode == .macNative {
                await store.refreshMacStatus(alsoInspectRemote: false)
                if store.localBuild.status == nil && !store.localBuild.buildWorkspacePath.isEmpty {
                    await store.localBuild.refreshStatus(shareAppPath: store.macShareAppPath, userTriggered: false)
                }
            } else {
                await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: true)
            }
        }
    }

    // MARK: - Header Trailings

    private var localBuildHeaderTrailing: some View {
        let lb = store.localBuild
        let running = lb.isBuilding
        let wsEmpty = lb.buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return HStack(spacing: 8) {
            if running {
                DangerButton(title: "中止构建", systemImage: "stop.fill", enabled: true) {
                    showStopLocalBuildConfirm = true
                }
            } else {
                Button {
                    Task { await lb.startBuild(modeOverride: .full, shareAppPath: store.macShareAppPath) }
                } label: {
                    Text("全量构建")
                        .font(.system(size: 11.5))
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(wsEmpty)

                Button {
                    Task { await lb.startBuild(modeOverride: .incremental, shareAppPath: store.macShareAppPath) }
                } label: {
                    Label("增量构建", systemImage: "hammer.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)
                .fixedSize()
                .disabled(wsEmpty)
            }

            Button {
                Task { await lb.refreshStatus(shareAppPath: store.macShareAppPath, userTriggered: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(HIGIconButtonStyle())
            .disabled(lb.loadingStatus)
            .help("刷新构建进程状态、磁盘容量与产物列表")
        }
    }

    private var windowsHeaderTrailing: some View {
        HStack(spacing: 8) {
            if store.isGameRunning {
                DangerButton(title: "强杀", systemImage: "xmark.octagon.fill", enabled: !store.isRunningTask) {
                    Task { await store.killGame(workspace: workspaceRoot) }
                }
            }

            // 唯一主拉取/更新入口（按选中/本地状态自动切换文案）
            let target = primarySyncTarget
            Button {
                Task { await store.syncBuild(workspace: workspaceRoot, revision: target.revision, fix: false) }
            } label: {
                if store.isRunningTask && !store.currentTaskTitle.contains("启动") {
                    ProgressView().controlSize(.small)
                } else {
                    Label(target.label, systemImage: target.icon)
                        .font(.system(size: 11.5))
                }
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(store.isRunningTask || store.status?.config_exists != true || isUpToDate)

            // 唯一启动跑测入口
            Button {
                Task { await store.launchGame(workspace: workspaceRoot) }
            } label: {
                if store.isRunningTask && store.currentTaskTitle.contains("启动") {
                    ProgressView().controlSize(.small)
                } else {
                    Label(store.isGameRunning ? "再启一个" : "启动跑测", systemImage: "play.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .buttonStyle(HIGProminentButtonStyle())
            .controlSize(.small)
            .fixedSize()
            .disabled(store.isRunningTask || !store.isInstalled || !store.isActiveEngineReady)

            // 刷新版本列表
            Button {
                Task { await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: true, userTriggered: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(HIGIconButtonStyle())
            .disabled(store.loadingStatus || store.loadingRevisions || store.isRunningTask)
            .help("刷新本地状态与 QAGM 最新版本列表")

            // 低频维护操作统一收进「更多」菜单
            Menu {
                if let dir = store.status?.local.repo_dir, !dir.isEmpty, FileManager.default.fileExists(atPath: dir) {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: dir))
                    } label: {
                        Label("在访达打开包目录", systemImage: "folder")
                    }
                } else {
                    Button {
                        let root = store.storageRoot.isEmpty
                            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Games/XYY_Client_Builds").path
                            : store.storageRoot
                        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(URL(fileURLWithPath: root))
                    } label: {
                        Label("打开存放根目录", systemImage: "folder")
                    }
                }

                Button {
                    showPlayerLogSheet = true
                    Task { await store.loadPlayerLog(workspace: workspaceRoot) }
                } label: {
                    Label("查看 Unity Player.log", systemImage: "doc.text.magnifyingglass")
                }

                Divider()

                Button {
                    showFixConfirm = true
                } label: {
                    Label("校验并按需修复（Range）", systemImage: "wrench.and.screwdriver")
                }
                .disabled(store.isRunningTask || store.isGameRunning || !(store.status?.local.has_manifest ?? store.status?.local.is_svn ?? false))

                Button(role: .destructive) {
                    showPurgeConfirm = true
                } label: {
                    Label("清空本地包释放空间…", systemImage: "trash")
                }
                .disabled(store.isRunningTask || store.isGameRunning || !store.hasLocalFiles)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24, height: 22)
            .help("目录、日志、校验修复与空间清理")
        }
    }

    private var macHeaderTrailing: some View {
        let pullLabel: String = {
            if !store.isMacAppInstalled { return "拉取 .app" }
            if store.isMacUpToDate { return "已是最新" }
            return "更新 .app"
        }()
        let pullIcon = store.isMacUpToDate ? "checkmark.circle" : "arrow.down.circle"

        return HStack(spacing: 8) {
            if store.isMacAppRunning {
                DangerButton(title: "强杀", systemImage: "xmark.octagon.fill", enabled: !store.isRunningTask) {
                    Task { await store.killMacApp() }
                }
            }

            Button {
                Task { await store.pullMacApp(force: false) }
            } label: {
                if store.isRunningTask && !store.currentTaskTitle.contains("启动") {
                    ProgressView().controlSize(.small)
                } else {
                    Label(pullLabel, systemImage: pullIcon)
                        .font(.system(size: 11.5))
                }
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(store.isRunningTask || !store.isMacPullURLValid || store.isMacUpToDate)

            Button {
                Task { await store.launchMacApp() }
            } label: {
                if store.isRunningTask && store.currentTaskTitle.contains("启动") {
                    ProgressView().controlSize(.small)
                } else {
                    Label(store.isMacAppRunning ? "再启一个" : "启动 Mac 版", systemImage: "play.fill")
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .buttonStyle(HIGProminentButtonStyle())
            .controlSize(.small)
            .fixedSize()
            .disabled(store.isRunningTask || !store.isMacAppInstalled)

            Button {
                Task { await store.refreshMacStatus(alsoInspectRemote: true, userTriggered: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(HIGIconButtonStyle())
            .disabled(store.macLoadingStatus || store.macInspectingRemote || store.isRunningTask)
            .help("刷新本地 .app 状态、局域网 IP 与远端清单")

            Menu {
                Button {
                    let dir = store.effectiveMacInstallDir
                    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(URL(fileURLWithPath: dir))
                } label: {
                    Label("在访达打开安装目录", systemImage: "folder")
                }

                Button {
                    showPlayerLogSheet = true
                    Task { await store.loadMacPlayerLog() }
                } label: {
                    Label("查看 Mac Unity Player.log", systemImage: "doc.text.magnifyingglass")
                }

                Divider()

                Button {
                    Task { await store.pullMacApp(force: true) }
                } label: {
                    Label("强制重新拉取 .app", systemImage: "arrow.down.circle")
                }
                .disabled(store.isRunningTask || !store.isMacPullURLValid)

                Button(role: .destructive) {
                    showMacPurgeConfirm = true
                } label: {
                    Label("清空本地 .app 释放空间…", systemImage: "trash")
                }
                .disabled(store.isRunningTask || store.isMacAppRunning || !store.isMacAppInstalled)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24, height: 22)
            .help("目录、日志、强制重拉与空间清理")
        }
    }

    // MARK: - Mac Native Pull & Installed List Cards

    private var macPullCard: some View {
        Card(
            title: "局域网拉取与目录设置",
            icon: "arrow.down.app.fill",
            subtitle: "从局域网拉取新版本，或从「Mac 本地构建」一键部署过来"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text("拉取地址")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .leading)

                    TextField("http://<局域网IP>:<端口>/manifest.json", text: $store.macPullURL)
                        .font(Theme.mono)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            Task { await store.checkMacRemoteManifest(savePreset: true, userTriggered: true) }
                        }

                    Button {
                        Task { await store.checkMacRemoteManifest(savePreset: true, userTriggered: true) }
                    } label: {
                        if store.macInspectingRemote {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("校验")
                        }
                    }
                    .controlSize(.small)
                    .disabled(!store.isMacPullURLValid || store.macInspectingRemote || store.isRunningTask)

                    Menu {
                        if store.macPullPresets.isEmpty {
                            Text("暂无已保存的预设地址")
                        } else {
                            ForEach(store.macPullPresets) { preset in
                                Button {
                                    store.macPullURL = preset.url
                                    Task { await store.checkMacRemoteManifest(savePreset: true, userTriggered: true) }
                                } label: {
                                    Text("\(preset.displayTitle)  (\(preset.url))")
                                }
                            }
                            Divider()
                        }
                        Button("保存当前地址为预设") {
                            store.saveCurrentMacPreset()
                        }
                        .disabled(!store.isMacPullURLValid)

                        if !store.macPullPresets.isEmpty {
                            Button("清空历史预设", role: .destructive) {
                                store.clearMacPresets()
                            }
                        }
                    } label: {
                        Label("预设", systemImage: "bookmark")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .fixedSize()
                }

                if !store.macPullURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !store.isMacPullURLValid {
                    Notice(icon: "exclamationmark.triangle.fill", color: .orange,
                           text: "URL 格式无效，请输入 http:// 或 https:// 开头的完整局域网地址。")
                } else if let err = store.macRemoteInspectError, !err.isEmpty {
                    Notice(icon: "xmark.octagon.fill", color: .red, text: err)
                } else if let rm = store.macRemoteManifest {
                    HStack(spacing: 8) {
                        Pill(text: "远端版本", color: .blue)
                        Text(rm.displayPackageTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                        if let cl = rm.cl, !cl.isEmpty {
                            Pill(text: "CL\(cl)", color: .purple)
                        }
                        Text(rm.size > 0 ? ByteCountFormatter.string(fromByteCount: rm.size, countStyle: .file) : "大小未知")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("拉取到此目录") {
                            Task { await store.pullMacApp() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!store.isMacPullURLValid || store.isRunningTask)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.wellBackground)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                }

                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Text("安装目录：")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Text(store.displayMacInstallDir)
                            .font(Theme.monoSmall)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("更改…") {
                            pickMacInstallDir()
                        }
                        .controlSize(.mini)
                        .disabled(store.isRunningTask)
                    }

                    HStack(spacing: 6) {
                        Text("显示")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Picker("", selection: $store.macDisplayMode) {
                            Text("默认").tag("default")
                            Text("窗口化").tag("windowed")
                            Text("全屏").tag("fullscreen")
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 78)

                        Picker("", selection: $store.macResolutionPreset) {
                            Text("默认分辨率").tag("default")
                            Text("1280×720").tag("1280x720")
                            Text("1600×900").tag("1600x900")
                            Text("1920×1080").tag("1920x1080")
                            Text("2560×1440").tag("2560x1440")
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(width: 108)
                    }

                    HStack(spacing: 6) {
                        Text("启动参数")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        TextField("可选，如 -popupwindow", text: $store.macExtraArgs)
                            .font(Theme.monoSmall)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 190)
                    }
                }
            }
        }
    }

    private var macInstalledListCard: some View {
        let apps = store.installedMacApps
        let selectedPath = store.selectedMacApp?.path ?? ""
        let builtArtifacts = store.localBuild.status?.artifacts ?? []
        let totalSize = apps.reduce(Int64(0)) { $0 + $1.size_bytes }
        return Card(
            title: "当前本地已有 .app 包",
            icon: "square.stack.3d.up.fill",
            subtitle: "扫描安装目录 \(store.displayMacInstallDir)（兼容 Helper 拉取、本地部署及手工放入的 .app）"
        ) {
            HStack(spacing: 8) {
                if !apps.isEmpty {
                    Pill(
                        text: "共 \(apps.count) 个 · \(ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file))",
                        color: .purple
                    )
                }
                Button {
                    let dir = store.effectiveMacInstallDir
                    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(URL(fileURLWithPath: dir))
                } label: {
                    Label("打开目录", systemImage: "folder")
                        .font(.system(size: 11))
                }
                .controlSize(.small)

                Button {
                    pickMacInstallDir()
                } label: {
                    Text("更改目录…")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
                .disabled(store.isRunningTask)

                Button {
                    store.platformMode = .macLocalBuild
                } label: {
                    Label("本地构建", systemImage: "hammer")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
            }
        } content: {
            if apps.isEmpty {
                VStack(spacing: 12) {
                    HIGEmptyState(
                        icon: "tray",
                        title: "当前安装目录暂无 Mac 原生 .app",
                        caption: "目录 \(store.displayMacInstallDir) 中未扫描到 .app 包。可更改目录、从下方局域网拉取，或一键部署本机已有构建产物。"
                    )
                    .frame(maxWidth: .infinity)

                    if !builtArtifacts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "hammer.circle.fill")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.purple)
                                Text("检测到本机「Mac 本地构建」已有 \(builtArtifacts.count) 个可用 .app 包：")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Spacer()
                            }
                            ForEach(builtArtifacts.prefix(3)) { art in
                                let artCl = art.cl ?? ""
                                let artTs = String(art.modified_iso.prefix(16)).replacingOccurrences(of: "T", with: " ")
                                HStack(spacing: 8) {
                                    Text(art.package_name)
                                        .font(Theme.monoSmall)
                                        .fontWeight(.semibold)
                                        .lineLimit(1)
                                    if !artCl.isEmpty {
                                        Pill(text: "CL\(artCl)", color: .blue)
                                    }
                                    Text("\(LocalBuildStore.formatBytes(art.size_bytes)) · \(artTs)")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.secondary)
                                    Spacer(minLength: 6)
                                    Button("直接启动") {
                                        Task { await store.launchMacApp(appPath: art.path) }
                                    }
                                    .controlSize(.mini)
                                    .disabled(store.isRunningTask)
                                    Button("部署到此目录") {
                                        Task {
                                            await store.deployLocalBuildToMacInstallDir(
                                                appPath: art.path,
                                                cl: artCl,
                                                buildTimestamp: art.build_timestamp ?? "",
                                                packageName: art.package_name
                                            )
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                    .disabled(store.isRunningTask || store.isDeployingLocalApp)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(Theme.wellBackground)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                            }
                        }
                        .padding(10)
                        .background(Color.purple.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                                .strokeBorder(Color.purple.opacity(0.20), lineWidth: 1)
                        )
                    }
                }
                .padding(.vertical, 6)
            } else {
                VStack(spacing: 6) {
                    ForEach(apps) { item in
                        let isSelected = (item.path == selectedPath)
                        HStack(spacing: 10) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 14))
                                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(item.package_name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    if let cl = item.cl, !cl.isEmpty {
                                        Pill(text: "CL\(cl)", color: .blue)
                                    }
                                    Pill(text: item.sourceKindLabel, color: item.sourceKindColor)
                                    if isSelected {
                                        Pill(text: "当前选中", color: .accentColor)
                                    }
                                    if item.running {
                                        Pill(text: "运行中", color: .green)
                                    }
                                }
                                Text("\(item.app_name) · v\(item.version)\((item.build_tag ?? "").isEmpty ? "" : " · \(item.build_tag!)")\((item.build_profile ?? "").isEmpty ? "" : " (\(item.build_profile!))")")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.primary.opacity(0.85))
                                    .textSelection(.enabled)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("\(ByteCountFormatter.string(fromByteCount: item.size_bytes, countStyle: .file)) · 更新 \(item.displayUpdatedAt) · \(Theme.shortenPath(item.path, keep: 3))")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(item.path)
                            }

                            Spacer(minLength: 8)

                            if !isSelected {
                                Button("切为当前") {
                                    store.selectedMacAppPath = item.path
                                }
                                .controlSize(.small)
                            }

                            if item.running {
                                Button("强杀") {
                                    Task { await store.killMacApp(appPath: item.path) }
                                }
                                .controlSize(.small)
                            } else {
                                Button("启动") {
                                    Task { await store.launchMacApp(appPath: item.path) }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(store.isRunningTask)
                            }

                            Button("访达") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                            }
                            .controlSize(.small)

                            Button("删除", role: .destructive) {
                                store.selectedMacAppPath = item.path
                                showMacPurgeConfirm = true
                            }
                            .controlSize(.small)
                            .disabled(item.running || store.isRunningTask)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(isSelected ? Color.accentColor.opacity(0.08) : Theme.wellBackground)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : Theme.border, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            store.selectedMacAppPath = item.path
                        }
                    }
                }
            }
        }
    }

    private func pickMacInstallDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择 Mac .app 安装目录"
        panel.directoryURL = URL(fileURLWithPath: store.effectiveMacInstallDir)
        if panel.runModal() == .OK, let url = panel.url {
            store.macInstallDir = url.path
            Task { await store.refreshMacStatus(alsoInspectRemote: false) }
        }
    }

    // MARK: - Environment Alerts

    @ViewBuilder
    private var environmentAlerts: some View {
        if let st = store.status {
            if !store.isWineMode && !st.crossover_installed {
                alertStrip(
                    icon: "exclamationmark.triangle.fill",
                    color: .red,
                    text: "未在 \(store.crossoverPath) 检测到 CrossOver，可在右侧重选路径或改用免费开源 Wine + Apple D3DMetal 备选方案。"
                ) {
                    Button("改用免费 Wine 备选") {
                        store.engineMode = "wine"
                        Task {
                            await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false)
                            if store.status?.wine_installed != true || store.status?.d3dmetal_installed != true {
                                showWineAgentSheet = true
                            }
                        }
                    }
                    .controlSize(.small)
                    Button("Agent 安装提示词…") {
                        showWineAgentSheet = true
                    }
                    .controlSize(.small)
                }
            } else if store.isWineMode && st.wine_installed != true {
                alertStrip(
                    icon: "wand.and.stars",
                    color: .orange,
                    text: "已启用免费「Wine + D3DMetal」备选模式，尚未检测到开源 Wine，请手动选择 Wine 路径或把安装提示词复制给 Agent 自动装好。"
                ) {
                    Button("打开 Agent 安装提示词…") {
                        showWineAgentSheet = true
                    }
                    .controlSize(.small)
                }
            } else if store.isWineMode && st.wine_installed == true && st.d3dmetal_installed != true {
                alertStrip(
                    icon: "bolt.trianglebadge.exclamationmark",
                    color: .orange,
                    text: "已检测到开源 Wine，但尚未装入 Apple 官方免费 D3DMetal (GPTK)，建议补装以获得接近 CrossOver 的满血帧率。"
                ) {
                    Button("补装 D3DMetal 提示词…") {
                        showWineAgentSheet = true
                    }
                    .controlSize(.small)
                }
            }
            if !st.config_exists {
                alertStrip(
                    icon: "doc.badge.ellipsis",
                    color: .orange,
                    text: "未在工作区找到 client/dev/tools/qagm/Build/launcher.conf，请先确认「设置」中的工程路径已同步。"
                ) {
                    EmptyView()
                }
            }
        }
    }

    private func alertStrip<Actions: View>(
        icon: String,
        color: Color,
        text: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11.5))
                    .foregroundStyle(color)
                Text(text)
                    .font(.system(size: 11.5))
                Spacer()
                actions()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(color.opacity(0.10))
            Divider()
        }
    }

    /// 按 (branch, revision) 结合本地元数据与已加载远端 revisions 列表补齐 CL 与完整流水线串
    private func resolvedWinBuildMeta(_ item: LauncherLocalBuildItem) -> (cl: String, note: String, isDev: Bool, isRelease: Bool, buildTime: String) {
        var cl = (item.cl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var note = (item.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var isDev = item.isDev
        var isRel = item.isRelease
        var buildTime = (item.build_time ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let sameBranch = item.is_active
            || store.selectedBranch == item.branch
            || store.selectedBranch.hasSuffix("/\(item.branch)")
        if sameBranch, !item.revision.isEmpty,
           let matched = store.revisions.first(where: { $0.revision == item.revision }) {
            if cl.isEmpty, let rc = matched.changelist, !rc.isEmpty { cl = rc }
            if note.isEmpty, !matched.message.isEmpty { note = matched.message }
            if !isDev && !isRel {
                isDev = matched.isDev
                isRel = matched.isRelease
            }
            if buildTime.isEmpty, !matched.date.isEmpty { buildTime = matched.date }
        }
        return (cl, note, isDev, isRel, buildTime)
    }

    // MARK: - Left Top Card: Local Existing Windows Packages

    private var windowsLocalBuildsCard: some View {
        let builds = store.localWinBuilds
        let totalBytes = builds.reduce(Int64(0)) { $0 + $1.size_bytes }

        return Card(
            title: "当前本地已有打包版",
            icon: "externaldrive.fill.badge.checkmark",
            subtitle: "实时扫描目录 \(displayStoragePath)（包含全部已拉取分支与手工放入的包）"
        ) {
            HStack(spacing: 6) {
                if !builds.isEmpty {
                    Pill(
                        text: "共 \(builds.count) 个 · \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))",
                        color: .purple
                    )
                }
                Button {
                    let root = store.storageRoot.isEmpty
                        ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Games/XYY_Client_Builds").path
                        : store.storageRoot
                    try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(URL(fileURLWithPath: root))
                } label: {
                    Label("打开目录", systemImage: "folder")
                        .font(.system(size: 11))
                }
                .controlSize(.small)

                Button("更改…") {
                    pickStorageRoot()
                }
                .controlSize(.small)
                .disabled(store.isRunningTask)
            }
        } content: {
            if store.loadingStatus && store.status == nil {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在扫描本地存放目录…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } else if builds.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    Text("目录 \(displayStoragePath) 下暂无已存在的 Windows 打包版，可在下方选择分支与版本后点击右上角拉取。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 6)
            } else {
                VStack(spacing: 6) {
                    ForEach(builds) { item in
                        let meta = resolvedWinBuildMeta(item)
                        let fullPipelineLine: String = {
                            var segs: [String] = []
                            if !meta.cl.isEmpty { segs.append("CL\(meta.cl)") }
                            if !meta.note.isEmpty { segs.append(meta.note) }
                            else if let pn = item.pipeline_note, !pn.isEmpty { segs.append(pn) }
                            return segs.joined(separator: " ")
                        }()
                        let appVer = (item.app_version ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                        HStack(spacing: 10) {
                            Image(systemName: item.is_active ? "checkmark.circle.fill" : "shippingbox.fill")
                                .font(.system(size: 14))
                                .foregroundStyle(item.is_active ? Color.accentColor : Color.purple.opacity(0.8))

                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(item.branch.isEmpty ? item.dir_name : item.branch)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                    if !item.revision.isEmpty {
                                        Pill(text: "r\(item.revision)", color: .indigo)
                                    }
                                    if !meta.cl.isEmpty {
                                        Pill(text: "CL\(meta.cl)", color: .teal)
                                    }
                                    if meta.isDev {
                                        Pill(text: "Dev", color: .blue)
                                    } else if meta.isRelease {
                                        Pill(text: "Rel", color: .green)
                                    }
                                    if item.is_active {
                                        Pill(text: "当前分支", color: .accentColor)
                                    }
                                    if !item.has_manifest {
                                        Pill(text: "本地目录", color: .orange)
                                    }
                                    if item.running {
                                        Pill(text: "运行中", color: .green)
                                    }
                                    if !item.exec_exists {
                                        Pill(text: "缺可执行文件", color: .red)
                                    }
                                }
                                if !fullPipelineLine.isEmpty {
                                    Text(fullPipelineLine)
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.primary.opacity(0.88))
                                        .textSelection(.enabled)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(fullPipelineLine)
                                }
                                Text(
                                    [
                                        appVer.isEmpty ? nil : "v\(appVer)",
                                        ByteCountFormatter.string(fromByteCount: item.size_bytes, countStyle: .file),
                                        meta.buildTime.isEmpty ? nil : "构建 \(meta.buildTime)",
                                        (item.updated_at ?? "").isEmpty ? nil : "安装 \(item.updated_at!)",
                                        Theme.shortenPath(item.repo_dir, keep: 2),
                                    ].compactMap { $0 }.joined(separator: " · ")
                                )
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help([item.repo_dir, fullPipelineLine, appVer.isEmpty ? "" : "客户端版本 v\(appVer)"].filter { !$0.isEmpty }.joined(separator: "\n"))
                            }

                            Spacer(minLength: 6)

                            if !item.is_active {
                                Button("切为当前") {
                                    Task { await store.switchToLocalWinBuild(item, workspace: workspaceRoot) }
                                }
                                .controlSize(.small)
                                .disabled(store.isRunningTask)
                            }

                            if item.running {
                                Button("强杀") {
                                    Task { await store.killGame(workspace: workspaceRoot) }
                                }
                                .controlSize(.small)
                            } else {
                                Button("启动") {
                                    Task {
                                        await store.launchGame(
                                            workspace: workspaceRoot,
                                            repoDir: item.repo_dir,
                                            labelOverride: item.shortTitle
                                        )
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(store.isRunningTask || !item.exec_exists || !store.isActiveEngineReady)
                            }

                            Button("访达") {
                                NSWorkspace.shared.open(URL(fileURLWithPath: item.repo_dir))
                            }
                            .controlSize(.small)

                            Button("删除", role: .destructive) {
                                pendingDeleteWinBuild = item
                            }
                            .controlSize(.small)
                            .disabled(item.running || store.isRunningTask)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(item.is_active ? Color.accentColor.opacity(0.08) : Theme.wellBackground)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                                .strokeBorder(item.is_active ? Color.accentColor.opacity(0.42) : Theme.border, lineWidth: 1)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Left Card: Clean Version Picker

    private var versionCard: some View {
        Card(
            title: "版本列表",
            icon: "shippingbox.fill",
            subtitle: "选中任意版本后点右上角即可拉取或增量切换（~20 GB，直写落盘零冗余）"
        ) {
            VStack(alignment: .leading, spacing: 10) {
                // 紧凑筛选工具条：分支 + 类型 + 搜索
                HStack(spacing: 8) {
                    Picker("", selection: $store.selectedBranch) {
                        if store.branches.isEmpty {
                            Text(store.selectedBranch).tag(store.selectedBranch)
                        } else {
                            ForEach(store.branches) { br in
                                Text(br.name).tag(br.path)
                            }
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .onChange(of: store.selectedBranch) { _, _ in
                        Task {
                            await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false)
                            await store.fetchRevisions(workspace: workspaceRoot)
                        }
                    }

                    HIGSegmentBar(
                        items: LauncherBuildFilter.allCases,
                        selection: $buildFilter,
                        title: { $0.label }
                    )

                    Spacer()

                    HIGSearchField(prompt: "筛选版本号 / CL…", text: $revSearch)
                        .frame(width: 165)
                }

                // 版本清单
                if store.loadingRevisions {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取 QAGM 分发服务打包记录…")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else if filteredRevisions.isEmpty {
                    HIGEmptyState(
                        icon: "shippingbox",
                        title: "暂无可显示的打包版本",
                        caption: "请确认内网已连通，然后点击右上角刷新图标重新拉取版本列表。"
                    )
                    .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(filteredRevisions) { item in
                                let selected = (store.selectedRevision == item.revision)
                                let isLocal = (store.currentLocalRevision == item.revision && store.isInstalled)

                                HStack(spacing: 7) {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(selected ? Color.accentColor : .secondary.opacity(0.5))

                                    Text("r\(item.revision)")
                                        .font(Theme.mono)
                                        .fontWeight(selected ? .semibold : .regular)
                                        .frame(width: 50, alignment: .leading)

                                    if item.isDev {
                                        Pill(text: "Dev", color: .blue)
                                    } else if item.isRelease {
                                        Pill(text: "Rel", color: .green)
                                    }

                                    if item.isDaily {
                                        Pill(text: "日版本", color: .red)
                                    }

                                    if let cl = item.changelist, !cl.isEmpty {
                                        Text("CL\(cl)")
                                            .font(Theme.monoSmall)
                                            .foregroundStyle(.secondary)
                                    }

                                    Text(item.message)
                                        .font(Theme.monoSmall)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    Spacer(minLength: 6)

                                    if isLocal {
                                        Pill(text: "当前本地", color: .purple)
                                    }

                                    Text(item.date)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .higHoverRow(selected: selected, cornerRadius: 6, paintSelected: true)
                                .onTapGesture {
                                    store.selectedRevision = item.revision
                                }
                            }
                        }
                        .padding(4)
                    }
                    .frame(minHeight: 300, maxHeight: 380)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.025))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Theme.border, lineWidth: 0.75)
                    )
                }

                // 轻量化底栏：存放路径（单行可改）+ 自动清理开关 + 计数
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text(displayStoragePath)
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("更改…") {
                            pickStorageRoot()
                        }
                        .controlSize(.mini)
                        .disabled(store.isRunningTask)

                        Spacer()

                        if !filteredRevisions.isEmpty {
                            Text("共 \(filteredRevisions.count) 个版本")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle("拉取新版本后自动清理其他旧分支/旧包（仅保留当前一份，省约 20 GB/份）", isOn: $store.autoCleanOtherBuilds)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .toggleStyle(.checkbox)
                }
            }
        }
    }

    private func pickStorageRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "选择存放目录"
        if !store.storageRoot.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: store.storageRoot)
        }
        if panel.runModal() == .OK, let url = panel.url {
            store.storageRoot = url.path
            Task { await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false) }
        }
    }

    // MARK: - Right Card: Dual Engine (CrossOver / Free Wine + D3DMetal) Config

    private var engineSelectionBinding: Binding<LauncherEngineOption> {
        Binding(
            get: { store.engineMode == "wine" ? .wine : .crossover },
            set: { newVal in
                store.engineMode = newVal.rawValue
                Task { await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false) }
            }
        )
    }

    private var crossoverCard: some View {
        Card(
            title: "运行引擎与配置",
            icon: "hare.fill",
            subtitle: store.perfPresetSummary
        ) {
            VStack(alignment: .leading, spacing: 10) {
                // 引擎切换：CrossOver vs 免费开源 Wine + D3DMetal
                HIGSegmentBar(
                    items: LauncherEngineOption.allCases,
                    selection: engineSelectionBinding,
                    title: { $0.label }
                )

                // 引擎路径选择（CrossOver 路径 或 Wine 路径）
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        StatusDot(on: store.isActiveEngineReady, size: 6)
                        Text(store.isWineMode ? "Wine 路径" : "CrossOver 路径")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if store.isWineMode {
                            let d3dOK = store.status?.d3dmetal_installed == true
                            Pill(text: d3dOK ? "D3DMetal 就绪" : "缺 D3DMetal", color: d3dOK ? .green : .orange)
                        }
                    }

                    HStack(spacing: 6) {
                        if store.isWineMode {
                            TextField("自动检测 Wine Crossover.app / wine", text: $store.winePath)
                                .font(Theme.monoSmall)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    Task { await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false) }
                                }
                            Button("选择…") {
                                pickEnginePath(isWine: true)
                            }
                            .controlSize(.small)
                        } else {
                            TextField("/Applications/CrossOver.app", text: $store.crossoverPath)
                                .font(Theme.monoSmall)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    Task { await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false) }
                                }
                            Button("选择…") {
                                pickEnginePath(isWine: false)
                            }
                            .controlSize(.small)
                        }
                    }

                    if store.isWineMode {
                        HStack(spacing: 6) {
                            if let detected = store.status?.wine_path, !detected.isEmpty, store.winePath.isEmpty {
                                Text("已自动识别：\(detected)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button {
                                showWineAgentSheet = true
                            } label: {
                                Label("Agent 安装提示词…", systemImage: "text.bubble")
                                    .font(.system(size: 10.5))
                            }
                            .controlSize(.mini)
                        }
                    }
                }

                Divider()

                // 日常高频控制
                HStack(spacing: 8) {
                    Text("分辨率")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .leading)
                    Picker("", selection: $store.windowMode) {
                        Text("1600×900 窗口（16:9 推荐）").tag("900p")
                        Text("1280×720 窗口（16:9 极速）").tag("720p")
                        Text("1920×1080 窗口（2K+ 屏）").tag("1080p")
                        Text("全屏（16:9 独占）").tag("fullscreen")
                        Text("跟随游戏默认").tag("native")
                    }
                    .labelsHidden()
                }

                if !store.isWineMode {
                    HStack(spacing: 8) {
                        Text("图形后端")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 60, alignment: .leading)
                        Picker("", selection: $store.graphicsBackend) {
                            Text("D3DMetal（推荐）").tag("d3dmetal")
                            Text("DXMT（纯 DX11）").tag("dxmt")
                            Text("DXVK（Vulkan）").tag("dxvk")
                        }
                        .labelsHidden()
                    }
                }

                Toggle("显示 Metal 性能 HUD（帧率 / GPU 耗时）", isOn: $store.enableMetalHud)
                    .font(.system(size: 11.5))
                    .toggleStyle(.checkbox)

                Divider()

                // 低频高级设置折叠，默认已锁定 Apple Silicon 最高帧率档位
                DisclosureGroup(isExpanded: $showAdvancedPerf) {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack(spacing: 6) {
                            Text(store.isWineMode ? "Prefix 名" : "独立容器")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .frame(width: 60, alignment: .leading)
                            TextField("XYY_Client", text: $store.bottleName)
                                .font(Theme.monoSmall)
                                .textFieldStyle(.roundedBorder)
                            if !store.isWineMode, let bottles = store.status?.bottles, !bottles.isEmpty {
                                Menu {
                                    Button("使用独立容器 XYY_Client") { store.bottleName = "XYY_Client" }
                                    Divider()
                                    ForEach(bottles, id: \.self) { b in
                                        Button(b) { store.bottleName = b }
                                    }
                                } label: {
                                    Image(systemName: "chevron.down.circle")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(.secondary)
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .frame(width: 22, height: 20)
                                .help("选择已有 CrossOver 容器")
                            }
                        }

                        HStack(spacing: 6) {
                            Text("Unity API")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .frame(width: 60, alignment: .leading)
                            Picker("", selection: $store.unityGfxApi) {
                                Text("自动（默认）").tag("auto")
                                Text("强制 DX11").tag("d3d11")
                                Text("强制 DX12").tag("d3d12")
                            }
                            .labelsHidden()
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Toggle("MSync 原生同步（WINEMSYNC=1）", isOn: $store.enableMSync)
                            Toggle("MetalFX 超分加速", isOn: $store.enableMetalFX)
                                .disabled(!store.isWineMode && store.graphicsBackend != "d3dmetal")
                            Toggle("Rosetta AVX2 指令加速", isOn: $store.enableAVX)
                            Toggle("Retina 2x 高分（关闭更流畅）", isOn: $store.highResMode)
                        }
                        .font(.system(size: 11))
                        .toggleStyle(.checkbox)

                        TextField("附加参数（如 -popupwindow）", text: $store.extraArgs)
                            .font(Theme.monoSmall)
                            .textFieldStyle(.roundedBorder)

                        HStack {
                            Spacer()
                            Button("恢复最高性能默认") {
                                store.applyBestPerformancePreset()
                            }
                            .controlSize(.mini)
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text("高级容器与性能参数")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }

                Text("启动后可切到「QA 御令台 (⌘5)」直连 127.0.0.1:8790 联调。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func pickEnginePath(isWine: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = isWine ? "选择 Wine 应用或可执行文件" : "选择 CrossOver.app"
        if panel.runModal() == .OK, let url = panel.url {
            if isWine {
                store.winePath = url.path
            } else {
                store.crossoverPath = url.path
            }
            Task { await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false) }
        }
    }

    // MARK: - Live Sync Progress Banner (Single Cancel Point)

    private var syncProgressBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(store.progressStage.isEmpty ? (store.lanHostStarting ? "正在打包 .app 并启动内网分享服务…" : store.currentTaskTitle) : store.progressStage)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Text(store.progressDetailText)
                    .font(Theme.monoSmall)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Button("中止") {
                    if store.lanHostStarting && !store.isRunningTask {
                        store.stopLanHostServer()
                    } else {
                        store.cancelActiveTask()
                    }
                }
                .controlSize(.mini)
            }

            if let frac = store.progressFraction {
                ProgressView(value: frac, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            if !store.progressCurrentFile.isEmpty {
                Text(store.progressCurrentFile)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.accentColor.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.75)
        )
    }

    // MARK: - Collapsible Log Drawer

    private var collapsedLogBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { store.showLogDrawer = true }
                } label: {
                    Label("日志（\(store.logs.count)）", systemImage: "chevron.up")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                Spacer()
                if let msg = store.lastMessage {
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(store.lastSuccess == false ? Color.red : .secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Theme.cardBackground)
        }
    }

    private var logDrawer: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
                .overlay(
                    Rectangle()
                        .fill(Color.clear)
                        .frame(height: 8)
                        .contentShape(Rectangle())
                        .onHover { inside in
                            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 2)
                                .onChanged { value in
                                    let base = logDragStartHeight ?? logDrawerHeight
                                    logDragStartHeight = base
                                    logDrawerHeight = min(max(base - value.translation.height, 110), 420)
                                }
                                .onEnded { _ in logDragStartHeight = nil }
                        )
                )

            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("拉取与启动日志")
                    .font(.system(size: 11.5, weight: .semibold))
                if store.isRunningTask {
                    ProgressView().controlSize(.mini)
                    Text(store.currentTaskTitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let msg = store.lastMessage {
                    Text("· \(msg)")
                        .font(.system(size: 11))
                        .foregroundStyle(store.lastSuccess == false ? Color.red : .secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("清空") { store.clearLogs() }
                    .controlSize(.mini)
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { store.showLogDrawer = false }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(HIGIconButtonStyle())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.cardBackground)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if store.logs.isEmpty {
                            Text("（暂无日志 · 选中版本后点击右上角拉取即可开始）")
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                                .padding(8)
                        } else {
                            ForEach(store.logs) { entry in
                                HStack(alignment: .top, spacing: 6) {
                                    Text("[\(entry.ts)]")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.secondary)
                                    Text(entry.message)
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(entry.color)
                                        .textSelection(.enabled)
                                }
                                .id(entry.id)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .onChange(of: store.logs.count) { _, _ in
                    if let last = store.logs.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .frame(height: logDrawerHeight)
            .background(Theme.canvasBackground)
        }
    }

    // MARK: - Free Wine + D3DMetal Agent Install Sheet

    private var wineAgentInstallSheet: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 16))
                    .foregroundStyle(.purple)
                VStack(alignment: .leading, spacing: 2) {
                    Text("免费开源 Wine + Apple D3DMetal (GPTK) · Agent 安装提示词")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("点击「一键复制给 Agent」，直接粘贴到你本机的 AI Agent（Antigravity / Cursor / Claude Code）即可全自动安装并写好路径。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(14)

            Divider()

            TextEditor(text: .constant(store.wineAgentInstallPrompt))
                .font(Theme.monoSmall)
                .scrollContentBackground(.hidden)
                .padding(10)
                .background(Theme.canvasBackground)

            Divider()

            HStack(spacing: 10) {
                if let st = store.status {
                    Pill(text: st.wine_installed == true ? "Wine 已就绪" : "未装 Wine", color: st.wine_installed == true ? .green : .orange)
                    Pill(text: st.d3dmetal_installed == true ? "D3DMetal 已就绪" : "未装 D3DMetal", color: st.d3dmetal_installed == true ? .green : .orange)
                }
                Spacer()
                Button("我已装好，立即复检") {
                    Task {
                        store.engineMode = "wine"
                        await store.refreshStatus(workspace: workspaceRoot, alsoFetchRemote: false)
                        if store.status?.wine_installed == true {
                            showWineAgentSheet = false
                            store.showNotice("已检测到开源 Wine（\(store.activeEngineLabel)），可直接启动跑测！", isError: false)
                        } else {
                            store.showNotice("暂未检测到开源 Wine，请确认 Agent 已完成安装或在右侧手动选择 Wine 路径。", isError: true)
                        }
                    }
                }
                .controlSize(.small)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(store.wineAgentInstallPrompt, forType: .string)
                    copiedWinePrompt = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        copiedWinePrompt = false
                    }
                } label: {
                    Label(copiedWinePrompt ? "已复制提示词" : "一键复制给 Agent", systemImage: copiedWinePrompt ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)

                Button("关闭") {
                    showWineAgentSheet = false
                }
                .controlSize(.small)
            }
            .padding(12)
            .background(Theme.cardBackground)
        }
        .frame(width: 720, height: 540)
    }

    // MARK: - Player.log Sheet

    private var playerLogSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Label(
                    store.platformMode == .macNative ? "Mac 原生 Unity Player.log" : "CrossOver 容器内 Unity Player.log",
                    systemImage: "doc.text.magnifyingglass"
                )
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if !store.playerLogPath.isEmpty {
                    Button("在访达显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: store.playerLogPath)])
                    }
                    .controlSize(.small)
                }
                Button("刷新") {
                    Task {
                        if store.platformMode == .macNative {
                            await store.loadMacPlayerLog()
                        } else {
                            await store.loadPlayerLog(workspace: workspaceRoot)
                        }
                    }
                }
                .controlSize(.small)
                Button("关闭") { showPlayerLogSheet = false }
                    .controlSize(.small)
            }
            .padding(12)
            Divider()
            ScrollView {
                Text(store.playerLogContent)
                    .font(Theme.monoSmall)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
        .frame(width: 760, height: 500)
    }
}
