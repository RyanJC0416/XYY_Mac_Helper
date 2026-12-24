import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct LocalBuildView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var store: LocalBuildStore
    @ObservedObject var launcherStore: LauncherStore

    struct LanArchiveCacheInfo: Equatable {
        let dirPath: String
        let archiveName: String
        let packageName: String
        let sizeBytes: Int64
    }

    @State private var showLibraryCleanConfirm: Bool = false
    @State private var pendingDeleteArtifact: LocalBuildArtifact? = nil
    @State private var showCleanLanCacheConfirm: Bool = false
    @State private var lanArchiveCaches: [LanArchiveCacheInfo] = []
    @State private var showFullLogSheet: Bool = false
    @State private var fullLogContent: String = ""
    @State private var copiedURL: String? = nil
    @State private var lanPortInput: String = "18080"
    @State private var hasLoadedOnce: Bool = false

    var body: some View {
        VStack(spacing: Theme.Metric.gap) {
            if let msg = store.noticeMessage, !msg.isEmpty {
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
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                        .fill((store.noticeIsError ? Color.orange : Color.green).opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                        .strokeBorder((store.noticeIsError ? Color.orange : Color.green).opacity(0.25), lineWidth: 1)
                )
            }

            if launcherStore.isDeployingLocalApp
                || launcherStore.lanHostStarting
                || (launcherStore.isRunningTask && !launcherStore.currentTaskTitle.contains("启动")) {
                deployOrPublishProgressBanner
            }

            liveStatusCard

            HStack(alignment: .top, spacing: Theme.Metric.gap) {
                VStack(spacing: Theme.Metric.gap) {
                    artifactsCard
                    lanHostDistributionCard
                    buildConfigCard
                }
                .frame(maxWidth: .infinity)

                diskAndCleanupCard
                    .frame(width: 350)
            }
        }
        .onAppear {
            guard !hasLoadedOnce else { return }
            hasLoadedOnce = true
            lanPortInput = String(launcherStore.macHostPort)
            refreshLanArchiveCaches()
            Task { await launcherStore.probeExistingLanHost() }
        }
        .onChange(of: launcherStore.lanHostRunning) { _, _ in
            refreshLanArchiveCaches()
        }
        .onChange(of: launcherStore.lanHostStarting) { _, _ in
            refreshLanArchiveCaches()
        }
        .alert("确认清空独立 Library 与 HybridCLRData 缓存？", isPresented: $showLibraryCleanConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认删除 Library", role: .destructive) {
                Task {
                    await store.cleanCache(
                        category: .library,
                        shareAppPath: launcherStore.macShareAppPath,
                        confirmLibrary: true
                    )
                }
            }
        } message: {
            Text("将删除独立打包工作区下的 Library/ 与 HybridCLRData/，不影响 P4 源码工作区。下次打包将触发全量资源重导入与全量编译（耗时较长）。")
        }
        .alert(
            "确认删除本地构建产物？",
            isPresented: Binding(
                get: { pendingDeleteArtifact != nil },
                set: { if !$0 { pendingDeleteArtifact = nil } }
            ),
            presenting: pendingDeleteArtifact
        ) { item in
            Button("取消", role: .cancel) { pendingDeleteArtifact = nil }
            Button("确认删除", role: .destructive) {
                let target = item
                pendingDeleteArtifact = nil
                Task {
                    await store.deleteArtifact(target, shareAppPath: launcherStore.macShareAppPath)
                }
            }
        } message: { item in
            Text("将永久删除 \(item.package_name)（\(LocalBuildStore.formatBytes(item.size_bytes))），不影响已部署到「Mac 原生 (.app)」目录的副本。")
        }
        .alert("确认清理内网分发归档缓存？", isPresented: $showCleanLanCacheConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认清理", role: .destructive) {
                clearLanArchiveCaches()
            }
        } message: {
            let total = lanArchiveCaches.reduce(Int64(0)) { $0 + $1.sizeBytes }
            Text("将删除 \(lanArchiveCaches.count) 份本地分发 .tar.gz 归档（共 \(LocalBuildStore.formatBytes(total))），不影响已构建的 .app 与已部署版本；下次开启分发时会自动重新打包。")
        }
        .sheet(isPresented: $showFullLogSheet) {
            fullLogSheet
        }
    }

    // MARK: - Top Full-Width Card: Live Progress / Idle Summary

    private var liveStatusCard: some View {
        let active = store.status?.active_build
        let running = store.isBuilding

        return Card(
            title: running ? "当前构建实时状态" : "本地构建概览",
            icon: running ? "hammer.circle.fill" : "checkmark.seal",
            subtitle: running
                ? (store.isExternalAttached
                    ? "已自动挂载后台构建 · PID \(active?.pid ?? 0)"
                    : "运行中 · PID \(active?.pid ?? 0)")
                : "暂无运行中的构建任务"
        ) {
            HStack(spacing: 6) {
                if running {
                    StatusDot(on: true, size: 7, pulsing: true)
                    if let pkg = active?.package_name, !pkg.isEmpty {
                        Pill(text: pkg, color: .purple)
                    }
                    Pill(
                        text: store.effectiveThermalProfile.label,
                        color: store.effectiveThermalProfile.badgeColor
                    )
                    Text(LocalBuildStore.formatDuration(store.effectiveElapsedSec))
                        .font(Theme.mono)
                        .foregroundStyle(.secondary)
                } else if let cl = store.status?.current_cl, !cl.isEmpty {
                    Pill(text: "当前 P4 CL\(cl)", color: .blue)
                }
            }
        } content: {
            if running {
                VStack(alignment: .leading, spacing: 10) {
                    phaseStepperView(activePhase: store.activePhaseEnum)

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            let phaseNum = active?.phase_index ?? store.activePhaseEnum.index
                            let phaseTitle = store.livePhaseLabel ?? active?.phase_label ?? store.activePhaseEnum.title
                            Text("阶段进度（\(phaseNum)/5）：\(phaseTitle)")
                                .font(.system(size: 11.5, weight: .semibold))
                            Spacer()
                            if let done = active?.step_done, let total = active?.step_total, total >= 2 {
                                let pct = store.effectiveFraction.map { String(format: " · %.1f%%", $0 * 100.0) } ?? ""
                                Text("\(done)/\(total)\(pct)")
                                    .font(Theme.mono)
                                    .foregroundStyle(.secondary)
                            } else if let frac = store.effectiveFraction {
                                Text(String(format: "%.1f%%（阶段估算）", frac * 100.0))
                                    .font(Theme.mono)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let frac = store.effectiveFraction {
                            ProgressView(value: frac, total: 1.0)
                                .progressViewStyle(.linear)
                                .tint(.accentColor)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                        }
                        // 实时活跃指标 + 日志快捷操作（同一行紧凑排布）
                        HStack(spacing: 10) {
                            if let imported = active?.imported_count, imported > 0 {
                                Label("已导入 \(imported) 项", systemImage: "doc.badge.gearshape")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.secondary)
                            }
                            if let libBytes = active?.library_bytes, libBytes > 0 {
                                Label("Library \(LocalBuildStore.formatBytes(libBytes))", systemImage: "internaldrive")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.secondary)
                            }
                            if let age = active?.log_age_sec {
                                Label("日志 \(LocalBuildStore.formatLogAge(age))", systemImage: "clock")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(age < 30 ? .green : .orange)
                            }
                            Spacer()
                            if let logPath = active?.log_path, !logPath.isEmpty {
                                Button("查看完整日志") {
                                    loadFullLog(path: logPath)
                                    showFullLogSheet = true
                                }
                                .controlSize(.small)
                                Button("在访达显示日志") {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: logPath)])
                                }
                                .controlSize(.small)
                            }
                        }
                    }

                    liveLogTailWell(lines: store.effectiveLogLines)
                }
            } else if let summary = store.status?.last_summary {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Pill(text: summary.success ? "上次构建成功" : "上次构建失败", color: summary.success ? .green : .red)
                        Pill(text: summary.package_name, color: .purple)
                        if let cl = summary.cl, !cl.isEmpty {
                            Pill(text: "CL\(cl)", color: .blue)
                        }
                        Pill(text: LocalThermalProfile(normalizing: summary.thermal).shortLabel, color: .secondary)
                        Spacer()
                        if let lp = summary.log_path, !lp.isEmpty, FileManager.default.fileExists(atPath: lp) {
                            Button("查看日志") {
                                loadFullLog(path: lp)
                                showFullLogSheet = true
                            }
                            .controlSize(.small)
                        }
                    }

                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 4) {
                            KV(key: "包体标识", value: summary.package_name)
                            KV(key: "构建模式", value: summary.mode == "full" ? "全量构建" : "增量构建")
                            KV(key: "耗时", value: LocalBuildStore.formatDuration(summary.duration_sec))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            KV(key: "完成时间", value: summary.finished_at.isEmpty ? "—" : summary.finished_at)
                            KV(key: "产物大小", value: summary.size_bytes > 0 ? LocalBuildStore.formatBytes(summary.size_bytes) : "—")
                            KV(key: "产物路径", value: summary.app_path ?? summary.archive_path ?? "—")
                        }
                    }

                    if let err = summary.error_message, !err.isEmpty {
                        Notice(icon: "exclamationmark.triangle.fill", color: .red, text: err)
                    }
                }
            } else {
                HIGEmptyState(
                    icon: store.buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "externaldrive.badge.plus"
                        : "hammer",
                    title: store.buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "请选择 Mac 独立构建工作区"
                        : "暂无构建记录",
                    caption: store.buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "在下方选择外置 APFS 打包工作区目录后，即可自动识别磁盘容量、缓存占用与正在运行的构建进程。"
                        : "点击右上角「增量构建」或「全量构建」开始打包；若外部脚本正在构建，将自动挂载实时进度。"
                )
                .frame(minHeight: 110)
            }
        }
    }

    private func phaseStepperView(activePhase: LocalBuildPhase) -> some View {
        HStack(spacing: 6) {
            ForEach(LocalBuildPhase.allCases) { phase in
                let done = phase.index < activePhase.index
                let current = phase.index == activePhase.index
                HStack(spacing: 5) {
                    if done {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    } else if current {
                        Image(systemName: "circle.inset.filled")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text("\(phase.index)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                            .background(Circle().fill(Color.primary.opacity(0.08)))
                    }
                    Text(phase.title)
                        .font(.system(size: 11, weight: current ? .semibold : .regular))
                        .foregroundStyle(current ? .primary : (done ? .primary : .secondary))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Metric.controlRadius, style: .continuous)
                        .fill(current ? Color.accentColor.opacity(0.11) : (done ? Color.green.opacity(0.07) : Theme.wellBackground))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Metric.controlRadius, style: .continuous)
                        .strokeBorder(current ? Color.accentColor.opacity(0.4) : Theme.border, lineWidth: 1)
                )
            }
        }
    }

    private func liveLogTailWell(lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("实时日志预览（最新 \(lines.count) 行）")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if lines.isEmpty {
                        Text("等待 Unity 日志输出…")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(lines.suffix(12).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(Theme.monoSmall)
                                .foregroundStyle(line.contains("error CS") || line.contains("FAIL") ? Color.red : .primary)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 118)
            .background(Theme.wellBackground)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                    .strokeBorder(Theme.border, lineWidth: 1)
            )
        }
    }

    // MARK: - Left Card 1: Workspace & Build Controls

    private var buildConfigCard: some View {
        Card(
            title: "工作区与构建配置",
            icon: "slider.horizontal.3",
            subtitle: store.isBuilding
                ? "构建中路径与模式已锁定；降噪档位支持随时热切换"
                : "所有路径仅保存在本机 UserDefaults"
        ) {
            if !store.isBuilding {
                Pill(text: "预计：\(store.previewPackageName)", color: .purple)
            }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                pickerRow(
                    label: "独立构建工作区",
                    placeholder: "选择外置 APFS 构建工作区根目录",
                    text: $store.buildWorkspacePath
                ) {
                    pickDirectory(title: "选择 Mac 独立构建工作区", current: store.buildWorkspacePath) { p in
                        store.buildWorkspacePath = p
                        Task { await store.refreshStatus(shareAppPath: launcherStore.macShareAppPath, userTriggered: false) }
                    }
                }

                HStack(spacing: 6) {
                    pickerRow(
                        label: "P4 源码工作区",
                        placeholder: "可选，用于解析当前 P4 CL 号",
                        text: $store.sourceWorkspacePath
                    ) {
                        pickDirectory(title: "选择 P4 源码工作区根目录", current: store.sourceWorkspacePath) { p in
                            store.sourceWorkspacePath = p
                            Task { await store.refreshStatus(shareAppPath: launcherStore.macShareAppPath, userTriggered: false) }
                        }
                    }
                    Button("从设置同步") {
                        store.syncSourceWorkspace(from: state.unityProjectPath)
                        Task { await store.refreshStatus(shareAppPath: launcherStore.macShareAppPath, userTriggered: false) }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }

                pickerRow(
                    label: "构建脚本 (.sh)",
                    placeholder: store.status?.resolved_script_path ?? "留空自动使用 Helper 内置构建脚本",
                    text: $store.buildScriptPath
                ) {
                    pickScriptFile(current: store.buildScriptPath) { p in
                        store.buildScriptPath = p
                        Task { await store.refreshStatus(shareAppPath: launcherStore.macShareAppPath, userTriggered: false) }
                    }
                }

                Divider()

                HStack(spacing: 10) {
                    Text("构建模式")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 96, alignment: .leading)
                    HIGSegmentBar(
                        items: LocalBuildMode.allCases,
                        selection: $store.buildMode,
                        title: { $0.label }
                    )
                    .disabled(store.isBuilding)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Text("负载 / 降噪档位")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .leading)
                        HIGSegmentBar(
                            items: LocalThermalProfile.allCases,
                            selection: Binding(
                                get: { store.effectiveThermalProfile },
                                set: { prof in
                                    store.requestSwitchThermal(prof, shareAppPath: launcherStore.macShareAppPath)
                                }
                            ),
                            title: { $0.label }
                        )
                        .disabled(store.isSwitchingThermal)
                        .allowsHitTesting(!store.isSwitchingThermal)
                        .opacity(store.isSwitchingThermal ? 0.55 : 1.0)
                        if store.isSwitchingThermal {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text("切换中…")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                            }
                        } else if store.isBuilding {
                            Pill(text: "实时热切换", color: .green)
                        }
                        Spacer()
                    }
                    Text(store.effectiveThermalProfile.detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 106)
                }

                HStack(spacing: 10) {
                    Text("附加参数")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 96, alignment: .leading)
                    TextField("可选，如 ,custom_key=val", text: $store.extraBuildArgs)
                        .font(Theme.monoSmall)
                        .textFieldStyle(.roundedBorder)
                        .disabled(store.isBuilding)
                }

                Toggle("构建完成后自动部署到 Mac 原生目录（\(launcherStore.effectiveMacInstallDirDisplay)）", isOn: $store.autoDeployToMacNative)
                    .font(.system(size: 11.5))
                    .toggleStyle(.checkbox)

                Toggle("构建完成后自动更新并启动本机内网分享服务（LAN Host）", isOn: $store.autoPublishLan)
                    .font(.system(size: 11.5))
                    .toggleStyle(.checkbox)
            }
        }
    }

    // MARK: - Top Deploy / LAN Publish Live Progress Banner

    private var deployOrPublishProgressBanner: some View {
        let titleText: String = {
            if !launcherStore.progressStage.isEmpty {
                return launcherStore.progressStage
            }
            if launcherStore.isDeployingLocalApp {
                return "正在部署 .app 到本机 Mac 原生目录…"
            }
            if launcherStore.lanHostStarting {
                return "正在打包 .app 并启动内网分发服务…"
            }
            return launcherStore.currentTaskTitle.isEmpty ? "正在执行分发任务…" : launcherStore.currentTaskTitle
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(titleText)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                if !launcherStore.progressDetailText.isEmpty {
                    Text(launcherStore.progressDetailText)
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button("中止") {
                    if launcherStore.lanHostStarting && !launcherStore.isRunningTask {
                        launcherStore.stopLanHostServer()
                    } else {
                        launcherStore.cancelActiveTask()
                    }
                }
                .controlSize(.mini)
            }

            if let frac = launcherStore.progressFraction {
                ProgressView(value: frac, total: 1.0)
                    .progressViewStyle(.linear)
                    .tint(.accentColor)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }

            if !launcherStore.progressCurrentFile.isEmpty {
                Text(launcherStore.progressCurrentFile)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                .fill(Color.accentColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Dedicated LAN Host Distribution Card

    private var lanHostDistributionCard: some View {
        let running = launcherStore.lanHostRunning
        let starting = launcherStore.lanHostStarting
        let latestApp = (store.status?.artifacts ?? []).first(where: { $0.kind == "app" })
        let activeSharePath = launcherStore.macShareAppPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSharePath = !activeSharePath.isEmpty ? activeSharePath : (latestApp?.path ?? "")
        let shareDisplayName: String = {
            if let matched = (store.status?.artifacts ?? []).first(where: { $0.path == effectiveSharePath }) {
                return matched.package_name
            }
            if !effectiveSharePath.isEmpty {
                let u = URL(fileURLWithPath: effectiveSharePath)
                let parent = u.deletingLastPathComponent().lastPathComponent
                return parent.hasPrefix("XYY_Mac_") ? parent : u.lastPathComponent
            }
            return ""
        }()
        let portStr = String(running ? launcherStore.lanHostPortActual : launcherStore.macHostPort)
        let activeShareURL: String? = running ? launcherStore.lanHostURLs.first(where: { !$0.isEmpty }) : nil
        let totalCacheBytes = lanArchiveCaches.reduce(Int64(0)) { $0 + $1.sizeBytes }

        return Card(
            title: "内网分发服务 (LAN Host)",
            icon: "antenna.radiowaves.left.and.right",
            subtitle: running
                ? "端口 \(portStr) 运行中 · 同事可在「Mac 原生 (.app)」粘贴地址拉取"
                : (starting ? "正在打包归档并启动 HTTP 分发服务…" : "未启动 · 点击右侧「启动分发」或上方产物行「局域网分发」")
        ) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    StatusDot(on: running, size: 7, pulsing: running || starting)
                    Text(running ? "分发中" : (starting ? "启动中" : "未启动"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(running ? Color.green : (starting ? Color.orange : Color.secondary))
                }

                if running || starting {
                    DangerButton(title: "停止分发", systemImage: "stop.fill", enabled: true) {
                        launcherStore.stopLanHostServer()
                    }
                } else {
                    Button {
                        if let p = Int(lanPortInput.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(p) {
                            launcherStore.macHostPort = p
                        } else {
                            lanPortInput = String(launcherStore.macHostPort)
                        }
                        if launcherStore.macShareAppPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let latest = latestApp {
                            launcherStore.macShareAppPath = latest.path
                            launcherStore.startLanHostServer(
                                forceRepack: false,
                                cl: latest.cl ?? "",
                                buildTimestamp: latest.build_timestamp ?? "",
                                packageName: latest.package_name
                            )
                        } else {
                            let matched = (store.status?.artifacts ?? []).first(where: { $0.path == effectiveSharePath })
                            launcherStore.startLanHostServer(
                                forceRepack: false,
                                cl: matched?.cl ?? "",
                                buildTimestamp: matched?.build_timestamp ?? "",
                                packageName: matched?.package_name ?? shareDisplayName
                            )
                        }
                    } label: {
                        Label("启动分发", systemImage: "play.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(effectiveSharePath.isEmpty)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                if let err = launcherStore.lanHostError, !err.isEmpty {
                    Notice(icon: "xmark.octagon.fill", color: .red, text: err)
                }

                // 第一行：分发地址栏 + 一键复制（仅运行中有真实地址时可交互）+ 端口与刷新
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: activeShareURL != nil ? "link.circle.fill" : "network.slash")
                            .font(.system(size: 12))
                            .foregroundStyle(activeShareURL != nil ? Color.green : Color.secondary)
                        if let url = activeShareURL {
                            Text(url)
                                .font(Theme.monoSmall)
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        } else {
                            Text(starting ? "正在准备归档并绑定端口 \(portStr)…" : "服务未启动，启动分发后将生成可复制的局域网地址")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Theme.wellBackground)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.controlRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Metric.controlRadius, style: .continuous)
                            .strokeBorder(activeShareURL != nil ? Color.green.opacity(0.4) : Theme.border, lineWidth: 1)
                    )

                    if let url = activeShareURL {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url, forType: .string)
                            copiedURL = url
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                                if copiedURL == url { copiedURL = nil }
                            }
                        } label: {
                            Label(copiedURL == url ? "已复制" : "一键复制分发地址", systemImage: copiedURL == url ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else {
                        Button {} label: {
                            Label("一键复制分发地址", systemImage: "doc.on.doc")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(true)
                    }

                    HStack(spacing: 4) {
                        Text("端口")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField("18080", text: $lanPortInput)
                            .font(Theme.monoSmall)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                            .disabled(running || starting)
                            .onChange(of: lanPortInput) { _, val in
                                if let p = Int(val.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(p) {
                                    launcherStore.macHostPort = p
                                }
                            }
                    }

                    MiniButton(icon: "arrow.clockwise", help: "刷新局域网 IP、服务状态与归档缓存") {
                        launcherStore.refreshDetectedLanIPs()
                        refreshLanArchiveCaches()
                        Task { await launcherStore.probeExistingLanHost() }
                    }
                }

                // 第二行：当前分发包 / 待分发包元数据
                if running, let hm = launcherStore.lanHostManifest {
                    HStack(spacing: 8) {
                        if let pkg = hm.package_name, !pkg.isEmpty {
                            Pill(text: pkg, color: .purple)
                        }
                        if let cl = hm.cl, !cl.isEmpty {
                            Pill(text: "CL\(cl)", color: .blue)
                        }
                        Text("\(hm.app_name) · \(ByteCountFormatter.string(fromByteCount: hm.size, countStyle: .file))")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("SHA256 \(String(hm.sha256.prefix(12)))…")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                    }
                } else if !shareDisplayName.isEmpty {
                    HStack(spacing: 6) {
                        Text("当前目标包：")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Pill(text: shareDisplayName, color: .purple)
                        Spacer()
                    }
                }

                Divider()

                // 第三行：本地分发归档缓存 (.tar.gz) 可视化与一键清理
                HStack(spacing: 8) {
                    Image(systemName: "archivebox")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    if lanArchiveCaches.isEmpty {
                        Text("分发归档缓存：暂无（首次启动分发时自动打包生成）")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                    } else {
                        let firstName = lanArchiveCaches.first?.archiveName ?? ""
                        let summaryText = lanArchiveCaches.count == 1
                            ? "归档缓存：\(firstName)（\(LocalBuildStore.formatBytes(totalCacheBytes))）"
                            : "归档缓存：\(lanArchiveCaches.count) 份 .tar.gz（共 \(LocalBuildStore.formatBytes(totalCacheBytes))）"
                        Text(summaryText)
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("访达") {
                            NSWorkspace.shared.open(lanHostCacheRootURL())
                        }
                        .controlSize(.mini)
                        Button("清理归档", role: .destructive) {
                            showCleanLanCacheConfirm = true
                        }
                        .controlSize(.mini)
                        .disabled(running || starting)
                    }
                }
            }
        }
    }

    private func lanHostCacheRootURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/XYY_Mac_Helper/launcher/lan_host", isDirectory: true)
    }

    private func refreshLanArchiveCaches() {
        let root = lanHostCacheRootURL()
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            lanArchiveCaches = []
            return
        }
        var items: [LanArchiveCacheInfo] = []
        for dir in children {
            let mfURL = dir.appendingPathComponent("manifest.json")
            var archiveName = ""
            var pkgName = dir.lastPathComponent
            var sizeBytes: Int64 = 0
            if let data = try? Data(contentsOf: mfURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                archiveName = (obj["archive"] as? String) ?? ""
                pkgName = (obj["package_name"] as? String) ?? pkgName
                if let n = obj["size"] as? NSNumber { sizeBytes = n.int64Value }
            }
            if sizeBytes == 0, let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
                for f in files {
                    if f.pathExtension == "gz" || f.pathExtension == "zst" || f.pathExtension == "tar" {
                        if archiveName.isEmpty { archiveName = f.lastPathComponent }
                        let rv = try? f.resourceValues(forKeys: [.fileSizeKey])
                        sizeBytes += Int64(rv?.fileSize ?? 0)
                    }
                }
            }
            if !archiveName.isEmpty || sizeBytes > 0 {
                items.append(LanArchiveCacheInfo(
                    dirPath: dir.path,
                    archiveName: archiveName.isEmpty ? pkgName : archiveName,
                    packageName: pkgName,
                    sizeBytes: sizeBytes
                ))
            }
        }
        lanArchiveCaches = items.sorted { $0.sizeBytes > $1.sizeBytes }
    }

    private func clearLanArchiveCaches() {
        let fm = FileManager.default
        var freed: Int64 = 0
        for item in lanArchiveCaches {
            freed += item.sizeBytes
            try? fm.removeItem(atPath: item.dirPath)
        }
        refreshLanArchiveCaches()
        store.noticeIsError = false
        store.noticeMessage = "已清理内网分发归档缓存，释放 \(LocalBuildStore.formatBytes(freed))"
    }

    // MARK: - Left Card 2: Chronological Artifacts & LAN Publish

    private var artifactsCard: some View {
        let artifacts = store.status?.artifacts ?? []
        return Card(
            title: "本地构建产物与内网发布",
            icon: "shippingbox.fill",
            subtitle: "按打包时间倒序排列（XYY_Mac_CL<cl>_<yyyyMMdd_HHmm>）"
        ) {
            HStack(spacing: 8) {
                if !launcherStore.lastDeployedPackageName.isEmpty {
                    Button {
                        launcherStore.platformMode = .macNative
                    } label: {
                        Label("前往「Mac 原生 (.app)」启动", systemImage: "play.circle")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                }
                if !artifacts.isEmpty {
                    Text("共 \(artifacts.count) 项")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        } content: {
            if artifacts.isEmpty {
                Text("当前 Build/OSX/Packages、Players 或 Archives 目录下尚无已打包产物。")
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 6) {
                    ForEach(artifacts) { item in
                        HStack(spacing: 8) {
                            Image(systemName: item.kind == "app" ? "app.badge.checkmark" : "doc.zipper")
                                .font(.system(size: 13))
                                .foregroundStyle(item.kind == "app" ? Color.accentColor : Color.secondary)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.package_name)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .lineLimit(1)
                                    if let cl = item.cl, !cl.isEmpty {
                                        Pill(text: "CL\(cl)", color: .blue)
                                    }
                                    if item.is_running {
                                        Pill(text: "运行中", color: .green)
                                    }
                                    if item.is_lan_shared && launcherStore.lanHostRunning {
                                        Pill(text: "内网分享中", color: .purple)
                                    }
                                }
                                Text("\(item.name) · \(LocalBuildStore.formatBytes(item.size_bytes)) · \(item.modified_iso)")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 6)

                            if item.kind == "app" {
                                Button("部署到本机") {
                                    Task {
                                        await launcherStore.deployLocalBuildToMacInstallDir(
                                            appPath: item.path,
                                            cl: item.cl ?? "",
                                            buildTimestamp: item.build_timestamp ?? "",
                                            packageName: item.package_name
                                        )
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(launcherStore.isRunningTask || launcherStore.isDeployingLocalApp)

                                Button(item.is_lan_shared && launcherStore.lanHostRunning ? "分发中" : "局域网分发") {
                                    launcherStore.publishLocalBuildToLanHost(
                                        appPath: item.path,
                                        cl: item.cl ?? "",
                                        buildTimestamp: item.build_timestamp ?? "",
                                        packageName: item.package_name
                                    )
                                }
                                .controlSize(.small)
                                .disabled((item.is_lan_shared && launcherStore.lanHostRunning) || launcherStore.lanHostStarting)
                            }

                            Button("在访达打开") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.path)])
                            }
                            .controlSize(.small)

                            Button("删除", role: .destructive) {
                                pendingDeleteArtifact = item
                            }
                            .controlSize(.small)
                            .disabled(item.is_running || item.is_lan_shared || store.isCleaning)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(Theme.wellBackground)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                                .strokeBorder(Theme.border, lineWidth: 1)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Right Card: Target Disk Capacity & Guarded Cache Cleanup

    private var diskAndCleanupCard: some View {
        let vol = store.status?.volume
        let dirs = store.status?.directories ?? []
        let running = store.isBuilding

        return Card(
            title: "目标硬盘容量与缓存清理",
            icon: "externaldrive.fill",
            subtitle: vol.map { "\($0.volume_name) (\($0.filesystem))" } ?? "等待选择工作区"
        ) {
            VStack(alignment: .leading, spacing: 11) {
                if let vol {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("挂载点 \(vol.mount_point)")
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text("可用 \(LocalBuildStore.formatBytes(vol.available_bytes)) / \(LocalBuildStore.formatBytes(vol.total_bytes))")
                                .font(Theme.monoSmall)
                                .foregroundStyle(.primary)
                        }

                        capacityBar(vol: vol)

                        HStack(spacing: 12) {
                            legendDot(color: .accentColor, label: "构建缓存 \(LocalBuildStore.formatBytes(vol.workspace_bytes))")
                            let otherUsed = max(Int64(0), vol.used_bytes - vol.workspace_bytes)
                            legendDot(color: Color.secondary.opacity(0.4), label: "其他已用 \(LocalBuildStore.formatBytes(otherUsed))")
                            legendDot(color: Theme.borderStrong, label: "可用 \(LocalBuildStore.formatBytes(vol.available_bytes))")
                        }
                    }
                } else {
                    Text("选择独立构建工作区后将显示卷宗实时容量与目录占用。")
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()

                if running {
                    Notice(
                        icon: "lock.fill",
                        color: .orange,
                        text: "检测到构建运行中（PID \(store.status?.active_build.pid ?? 0)），已锁定运行期依赖缓存目录防止误删。"
                    )
                }

                // 目录占用明细
                VStack(alignment: .leading, spacing: 5) {
                    Text("目录占用明细")
                        .font(.system(size: 11.5, weight: .semibold))

                    if dirs.isEmpty {
                        Text("暂无目录统计")
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(dirs) { dir in
                            HStack(spacing: 6) {
                                if dir.locked_by_active_build {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.orange)
                                }
                                Text(dir.label)
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Spacer()
                                Text(dir.exists ? LocalBuildStore.formatBytes(dir.size_bytes) : "—")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(dir.exists ? .primary : .secondary)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Divider()

                // 分项清理控制
                VStack(alignment: .leading, spacing: 8) {
                    Text("安全分项清理")
                        .font(.system(size: 11.5, weight: .semibold))

                    HStack(spacing: 8) {
                        Text("保留最新")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Stepper("\(store.keepLatestPlayers) 份", value: $store.keepLatestPlayers, in: 0...10)
                            .font(.system(size: 11))
                            .disabled(store.isCleaning)
                        Spacer()
                    }

                    Button {
                        Task {
                            await store.cleanCache(
                                category: .oldPlayers,
                                keepLatest: store.keepLatestPlayers,
                                shareAppPath: launcherStore.macShareAppPath
                            )
                        }
                    } label: {
                        Label("清理旧包体（保留最新 \(store.keepLatestPlayers) 份）", systemImage: "shippingbox")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .controlSize(.small)
                    .disabled(store.isCleaning || store.status == nil)

                    Button {
                        Task {
                            await store.cleanCache(
                                category: .logs,
                                keepLatest: 0,
                                shareAppPath: launcherStore.macShareAppPath
                            )
                        }
                    } label: {
                        Label(running ? "清理非活跃构建日志" : "清理构建日志", systemImage: "doc.text")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .controlSize(.small)
                    .disabled(store.isCleaning || store.status == nil)

                    Button {
                        Task {
                            await store.cleanCache(
                                category: .tempCache,
                                shareAppPath: launcherStore.macShareAppPath
                            )
                        }
                    } label: {
                        Label("清理临时 AB / 编译缓存", systemImage: "trash.slash")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .controlSize(.small)
                    .disabled(running || store.isCleaning || store.status == nil)

                    HStack {
                        DangerButton(
                            title: "清理独立 Library…",
                            systemImage: "exclamationmark.triangle",
                            enabled: !running && !store.isCleaning && store.status != nil
                        ) {
                            showLibraryCleanConfirm = true
                        }
                        Spacer()
                        if store.isCleaning {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func capacityBar(vol: LocalBuildVolumeInfo) -> some View {
        let total = max(1.0, Double(vol.total_bytes))
        let wsRatio = min(1.0, max(0.0, Double(vol.workspace_bytes) / total))
        let usedRatio = min(1.0, max(wsRatio, Double(vol.used_bytes) / total))
        let otherRatio = max(0.0, usedRatio - wsRatio)

        return GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Theme.wellBackground)
                HStack(spacing: 0) {
                    if wsRatio > 0 {
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: max(3, w * wsRatio))
                    }
                    if otherRatio > 0 {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.35))
                            .frame(width: max(2, w * otherRatio))
                    }
                    Spacer(minLength: 0)
                }
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            }
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(Theme.border, lineWidth: 1)
            )
        }
        .frame(height: 10)
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    // MARK: - Pickers & Log Sheet

    private func pickerRow(
        label: String,
        placeholder: String,
        text: Binding<String>,
        onPick: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            TextField(placeholder, text: text)
                .font(Theme.monoSmall)
                .textFieldStyle(.roundedBorder)
                .disabled(store.isBuilding)
            Button("选择…", action: onPick)
                .controlSize(.small)
                .disabled(store.isBuilding)
        }
    }

    private func pickDirectory(title: String, current: String, onSelect: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = title
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) {
            panel.directoryURL = URL(fileURLWithPath: trimmed)
        }
        if panel.runModal() == .OK, let url = panel.url {
            onSelect(url.path)
        }
    }

    private func pickScriptFile(current: String, onSelect: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.shellScript, .unixExecutable, .plainText]
        panel.prompt = "选择构建脚本"
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: trimmed).deletingLastPathComponent()
        } else if !store.buildWorkspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            panel.directoryURL = URL(fileURLWithPath: store.buildWorkspacePath)
        }
        if panel.runModal() == .OK, let url = panel.url {
            onSelect(url.path)
        }
    }

    private func loadFullLog(path: String) {
        if let txt = try? String(contentsOfFile: path, encoding: .utf8) {
            let lines = txt.split(separator: "\n", omittingEmptySubsequences: false)
            fullLogContent = lines.suffix(400).joined(separator: "\n")
        } else {
            fullLogContent = "无法读取日志文件：\(path)"
        }
    }

    private var fullLogSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Label("本地构建日志（末尾 400 行）", systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let lp = store.status?.active_build.log_path ?? store.status?.last_summary?.log_path, !lp.isEmpty {
                    Button("在访达显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: lp)])
                    }
                    .controlSize(.small)
                    Button("刷新") {
                        loadFullLog(path: lp)
                    }
                    .controlSize(.small)
                }
                Button("关闭") { showFullLogSheet = false }
                    .controlSize(.small)
            }
            .padding(12)
            Divider()
            ScrollView {
                Text(fullLogContent)
                    .font(Theme.monoSmall)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
        }
        .frame(width: 820, height: 540)
    }
}
