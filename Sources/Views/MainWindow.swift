import SwiftUI
import AppKit

enum PathPickerKind {
    case file, directory
}

/// 表单里的「标签 + 路径输入 + 选择…」行
struct PathRow: View {
    let label: String
    @Binding var path: String
    let kind: PathPickerKind
    var placeholder: String = ""

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            TextField(placeholder, text: $path)
                .font(Theme.mono)
                .textFieldStyle(.roundedBorder)
            Button("选择…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = (kind == .file)
                panel.canChooseDirectories = (kind == .directory)
                panel.allowsMultipleSelection = false
                panel.resolvesAliases = true
                if !path.isEmpty {
                    let base = URL(fileURLWithPath: path)
                    panel.directoryURL = (kind == .directory) ? base : base.deletingLastPathComponent()
                }
                if panel.runModal() == .OK, let url = panel.url {
                    path = url.path
                }
            }
            .controlSize(.small)
        }
    }
}

// MARK: - 统一工作台外壳（NavigationSplitView）

struct WorkbenchWindow: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var visitedSections: Set<HelperNavSection> = [.overview]
    @State private var hasBootstrappedWindow: Bool = false

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .buttonStyle(HIGPushButtonStyle())
                .navigationSplitViewColumnWidth(min: 192, ideal: 208, max: 232)
        } detail: {
            VStack(spacing: 0) {
                GlobalUpdateBanner()
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .buttonStyle(HIGPushButtonStyle())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.canvasBackground)
        }
        .navigationSplitViewStyle(.balanced)
        .onAppear {
            visitedSections.insert(state.activeSection)
            state.openTapdFloatHandler = { openWindow(id: "tapd-float") }
            state.openQagmFloatHandler = { openWindow(id: "qagm-float") }
            state.openPspFloatHandler = { openWindow(id: "psp-float") }
            if state.pendingOpenTapdFloat {
                state.pendingOpenTapdFloat = false
                openWindow(id: "tapd-float")
            }
            if state.pendingOpenQagmFloat {
                state.pendingOpenQagmFloat = false
                openWindow(id: "qagm-float")
            }
            if state.pendingOpenPspFloat {
                state.pendingOpenPspFloat = false
                openWindow(id: "psp-float")
            }
            if !hasBootstrappedWindow {
                hasBootstrappedWindow = true
                state.refreshWatchdog()
                state.refreshProcessList()
                state.refreshInjector()
                state.refreshUnityMcp(silent: true)
            }
        }
        .onChange(of: state.activeSection) { _, newSec in
            visitedSections.insert(newSec)
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            // 品牌区
            HStack(spacing: 9) {
                AppMark()
                VStack(alignment: .leading, spacing: 1) {
                    Text("XYY_Mac_Helper")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Text("v\(Updater.currentVersion())")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                        if case .available(let ver, _) = state.updateStatus {
                            Button {
                                state.dismissedUpdateBannerVersion = ""
                            } label: {
                                Text("新 v\(ver)")
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.accentColor))
                            }
                            .buttonStyle(.plain)
                            .help("点击展开顶部更新横幅")
                        }
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            List(selection: $state.activeSection) {
                Section("工作台") {
                    ForEach(HelperNavSection.workspaceItems) { sec in
                        sidebarRow(sec)
                            .tag(sec)
                    }
                }
                Section("系统") {
                    ForEach(HelperNavSection.systemItems) { sec in
                        sidebarRow(sec)
                            .tag(sec)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            Divider()

            // 侧栏底部常驻状态 + 快捷打开浮窗
            HStack(spacing: 7) {
                StatusDot(on: state.watchdogStatus.running, size: 7)
                Text(state.watchdogStatus.running ? "卡死监控守护中" : "监控未开启")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    openWindow(id: "tapd-float")
                } label: {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(HIGIconButtonStyle())
                .foregroundStyle(.secondary)
                .help("打开置顶 TAPD 浮窗")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
    }

    @ViewBuilder
    private func sidebarRow(_ sec: HelperNavSection) -> some View {
        HStack(spacing: 8) {
            Image(systemName: sec.icon)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 18)
            Text(sec.title)
                .font(.system(size: 12.5))
            Spacer(minLength: 4)
            sidebarBadge(for: sec)
        }
        .padding(.vertical, 2)
        .higHoverRow(selected: state.activeSection == sec, cornerRadius: 6)
    }

    @ViewBuilder
    private func sidebarBadge(for sec: HelperNavSection) -> some View {
        switch sec {
        case .exporter:
            if state.binToolsServiceState.isActive {
                Circle().fill(Color.green).frame(width: 6, height: 6)
            }
        case .tapd:
            if state.tapdStore.activeCount > 0 {
                Text("\(state.tapdStore.activeCount)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
            }
        case .qagm:
            if state.qagmStore.isConnected {
                Circle().fill(Color.green).frame(width: 6, height: 6)
            }
        case .psp:
            if state.pspStore.isConnected {
                Circle()
                    .fill(state.pspStore.serviceStateColor)
                    .frame(width: 6, height: 6)
            }
        case .launcher:
            LauncherSidebarBadge(store: state.launcherStore, localBuild: state.launcherStore.localBuild)
        case .renderAdapt:
            if !state.injectSummary.allOK {
                Circle()
                    .fill(!state.injectSummary.notInP4.isEmpty || !state.injectSummary.patchProblems.isEmpty ? Color.red : Color.orange)
                    .frame(width: 6, height: 6)
            }
        case .settings:
            if case .available = state.updateStatus {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
            } else if state.unityProjectPath.isEmpty || state.unityEditorBinary.isEmpty || state.p4Error != nil {
                Circle().fill(Color.orange).frame(width: 6, height: 6)
            }
        case .overview, .submit:
            EmptyView()
        }
    }

    private var detailContent: some View {
        ZStack {
            ForEach(HelperNavSection.allCases) { sec in
                if visitedSections.contains(sec) || state.activeSection == sec {
                    let isActive = (state.activeSection == sec)
                    sectionView(for: sec)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isActive ? 1 : 0)
                        .allowsHitTesting(isActive)
                        .accessibilityHidden(!isActive)
                        .zIndex(isActive ? 1 : 0)
                }
            }
        }
    }

    @ViewBuilder
    private func sectionView(for sec: HelperNavSection) -> some View {
        switch sec {
        case .overview:
            OverviewView()
        case .exporter:
            ExporterView()
        case .submit:
            SubmitView()
        case .tapd:
            TapdWidgetView(isFloatingWindow: false)
        case .qagm:
            QagmView(isFloatingWindow: false)
        case .psp:
            PspView(isFloatingWindow: false)
        case .launcher:
            LauncherView(store: state.launcherStore)
        case .renderAdapt:
            RenderAdaptPageView()
        case .settings:
            SettingsPageView()
        }
    }
}

private struct LauncherSidebarBadge: View {
    @ObservedObject var store: LauncherStore
    @ObservedObject var localBuild: LocalBuildStore

    var body: some View {
        if store.isGameRunning
            || store.isMacAppRunning
            || store.lanHostRunning
            || localBuild.isBuilding {
            Circle().fill(Color.green).frame(width: 6, height: 6)
        }
    }
}

/// 左上角的小标志：圆角方块 + 盾牌
struct AppMark: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.20, green: 0.24, blue: 0.32),
                                              Color(red: 0.10, green: 0.12, blue: 0.17)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: "shield.lefthalf.filled")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 26, height: 26)
    }
}

// MARK: - 总览页

struct OverviewView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            HIGPageHeader(
                title: "总览",
                subtitle: "工程 \(Theme.shortenPath(state.unityProjectPath, keep: 3))",
                icon: "shield.lefthalf.filled",
                iconColor: .blue
            ) {
                HStack(spacing: 8) {
                    UpdateBadge()
                    Button {
                        state.refreshWatchdog()
                        state.refreshProcessList()
                        state.refreshInjector()
                        state.refreshLingshuTools()
                        state.refreshUnityMcp()
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            ScrollView {
                VStack(spacing: Theme.Metric.gap) {
                    HeroStatus()
                    HStack(alignment: .top, spacing: Theme.Metric.gap) {
                        WatchdogCard()
                        UnityProcessCard()
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    ServicesCard()
                    LogCard()
                }
                .padding(Theme.Metric.windowPad)
            }
        }
    }
}

// MARK: - 总览状态横幅（含行内快捷操作）

struct HeroStatus: View {
    @EnvironmentObject var state: AppState

    private var watchdogOn: Bool { state.watchdogStatus.running }
    private var editorOn: Bool { state.unityProcesses.editorRunning }
    private var injectOK: Bool {
        state.injectSummary.contentOK
            && !patchPending
            && (state.injectSummary.p4OK || state.injectSummary.p4Error != nil || !state.injectSummary.p4Known)
    }
    private var notInP4: Bool { state.injectSummary.p4Known && !state.injectSummary.notInP4.isEmpty }
    private var patchPending: Bool { state.injectSummary.patchesPending > 0 || !state.injectSummary.patchProblems.isEmpty }

    private var level: (icon: String, text: String, color: Color, neutral: Bool) {
        if let evt = state.lastKillEvent, Date().timeIntervalSince(evt.date) < 300 {
            return ("bolt.trianglebadge.exclamationmark.fill", "刚刚拦下一次卡死，Editor 已被结束", .red, false)
        }
        if editorOn && !watchdogOn {
            return ("exclamationmark.shield.fill", "Unity 在运行，但卡死监控未开启", .orange, false)
        }
        if notInP4 {
            return ("exclamationmark.triangle.fill", "渲染适配脚本未纳入 P4 CL，下次 sync 会被清理", .red, false)
        }
        if !injectOK {
            return ("arrow.triangle.2.circlepath", "工程里的渲染适配脚本与 App 不一致，需要同步", .orange, false)
        }
        if watchdogOn {
            return ("checkmark.shield.fill", editorOn ? "受保护中 · Unity 正在运行" : "受保护中 · 等待 Unity 启动", .green, false)
        }
        return ("shield", "空闲 · Unity 未运行", .secondary, true)
    }

    var body: some View {
        let l = level
        HStack(spacing: 12) {
            Image(systemName: l.icon)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(l.color)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(l.text)
                    .font(.system(size: 13.5, weight: .semibold))
                Text("工程 \(Theme.shortenPath(state.unityProjectPath, keep: 3))")
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if editorOn && !watchdogOn {
                Button("开启监控") {
                    state.activateWatchdog()
                }
                .controlSize(.small)
                .buttonStyle(HIGProminentButtonStyle())
                .fixedSize()
            } else if notInP4 || !injectOK {
                Button("前往处理") {
                    state.activeSection = .renderAdapt
                }
                .controlSize(.small)
                .buttonStyle(HIGProminentButtonStyle())
                .fixedSize()
            }
        }
        .padding(.horizontal, Theme.Metric.cardPad)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous)
                .fill(l.neutral ? Theme.cardBackground : l.color.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous)
                .strokeBorder(l.neutral ? Theme.border : l.color.opacity(0.28), lineWidth: 1)
        )
    }
}

// MARK: - 运行环境与协同服务（分组列表风格）

struct ServicesCard: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    private var targets: [InjectorTarget] { state.injectorTargets.scriptsWithMetaMerged }
    private var synced: Int { targets.filter { $0.status == .inSync }.count }

    var body: some View {
        Card(
            title: "运行环境与协同服务",
            icon: "square.stack.3d.up",
            subtitle: CrossOverWine.available ? "CrossOver \(CrossOverWine.bottle) 就绪" : "未检测到 CrossOver"
        ) {
            HStack(spacing: 6) {
                MiniButton(icon: "arrow.clockwise", help: "刷新服务状态") {
                    state.refreshLingshuTools()
                    state.refreshInjector()
                    state.refreshUnityMcp()
                }
            }
        } content: {
            HIGSettingRow(
                icon: "cpu",
                iconColor: state.injectSummary.allOK ? .green : .orange,
                title: "Mac 工程适配（\(targets.count) 脚本 · \(state.filePatchRows.count) 补丁）",
                subtitle: "Metal 运行时脚本、体积云、BinTools、P4、Wwise 与 Unity MCP 跨平台适配"
            ) {
                HStack(spacing: 8) {
                    InjectStatusPills(summary: state.injectSummary, syncedCount: synced, total: targets.count)
                    Button(state.injectSummary.allOK ? "管理" : "处理") {
                        state.activeSection = .renderAdapt
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            Divider()

            HIGSettingRow(
                icon: "bolt.horizontal.circle",
                iconColor: state.binToolsServiceState.isActive ? .green : .secondary,
                title: "BinTools 自动服务（\(state.binToolsServiceState.label)）",
                subtitle: "监听 excel / rule / BinToolsConfig，改表 1 秒后自动增量构建 data.bytes"
            ) {
                HStack(spacing: 8) {
                    if state.binToolsServiceState.isActive {
                        Button("增量构建") { state.triggerBinToolsServiceRun() }
                            .controlSize(.small)
                            .disabled(state.binToolsServiceState == .building)
                            .fixedSize()
                    }
                    Toggle("", isOn: Binding(
                        get: { state.binToolsServiceState.isActive },
                        set: { $0 ? state.startBinToolsService() : state.stopBinToolsService() }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .tint(.green)
                }
            }

            Divider()

            unityMcpRow

            Divider()

            HIGSettingRow(
                icon: "checklist",
                iconColor: .blue,
                title: "TAPD 看板与 P4 提交关联",
                subtitle: state.tapdStore.isAuthorized
                    ? "已授权 · \(state.tapdStore.activeCount) 个进行中单子"
                    : "浏览器一键 MCP 授权，同步本人 Story / Task / Bug"
            ) {
                HStack(spacing: 6) {
                    Button("看板") {
                        state.activeSection = .tapd
                    }
                    .controlSize(.small)
                    .fixedSize()
                    Button("浮窗") {
                        openWindow(id: "tapd-float")
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            Divider()

            HIGSettingRow(
                icon: "wand.and.stars",
                iconColor: state.qagmStore.isConnected ? .green : .indigo,
                title: "QA 御令台（Mac 原生）",
                subtitle: state.qagmStore.isConnected
                    ? "已连接 Unity 桥接 · \(state.qagmStore.status?.roleName ?? "")"
                    : "GM 指令、战斗开关、NPC/GOAP、任务真完成与实时监控"
            ) {
                HStack(spacing: 6) {
                    Button("打开") {
                        state.activeSection = .qagm
                    }
                    .controlSize(.small)
                    .fixedSize()
                    Button("独立窗") {
                        openWindow(id: "qagm-float")
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            Divider()

            HIGSettingRow(
                icon: "shippingbox.fill",
                iconColor: state.pspStore.isConnected ? state.pspStore.serviceStateColor : .teal,
                title: "PSP 服务器版本（Mac 原生）",
                subtitle: state.pspStore.isConnected
                    ? "已连接 \(state.pspStore.selectedServerName) · \(state.pspStore.serviceStateLabel)"
                    : "SSH 复用锁服、MD5 差异上传热更、版本更新与角色存档"
            ) {
                HStack(spacing: 6) {
                    Button("打开") {
                        state.activeSection = .psp
                    }
                    .controlSize(.small)
                    .fixedSize()
                    Button("独立窗") {
                        openWindow(id: "psp-float")
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }

            let wineRows = state.lingshuTools.filter { $0.spec.id != "qagm" && $0.spec.id != "psp" }
            if !wineRows.isEmpty {
                Divider()
                HStack(spacing: 10) {
                    ForEach(wineRows) { row in
                        HStack(spacing: 8) {
                            Image(systemName: row.spec.symbol)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 5) {
                                    Text(row.spec.title)
                                        .font(.system(size: 12, weight: .semibold))
                                    StatusDot(on: row.running, size: 6)
                                }
                                Text(row.spec.subtitle)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if row.running {
                                Button("关闭") { state.stopLingshuTool(row.spec) }
                                    .controlSize(.small)
                            } else {
                                Button("启动") { state.launchLingshuTool(row.spec) }
                                    .controlSize(.small)
                                    .disabled(!row.exists || !CrossOverWine.available)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous).fill(Theme.wellBackground))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous).strokeBorder(Theme.border, lineWidth: 1))
                    }
                }
                .padding(.top, 2)
            }

            if !state.lingshuMessage.isEmpty {
                Text(state.lingshuMessage)
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var unityMcpRow: some View {
        let st = state.unityMcpStatus
        let connected = st?.editor_connected == true
        let serverUp = st?.server_running == true
        let autoEnabled = (st?.local_settings.autoStartServer == true) && (st?.local_settings.autoConnectExternalServer == true)
        let registeredLabels = (st?.deployments ?? []).filter(\.registered).map(\.label)

        let titleState: String = {
            if state.unityMcpBusy { return "处理中…" }
            if connected { return st?.is_compiling == true ? "Unity 已连接 · 编译中" : "Unity 已连接" }
            if serverUp { return "服务在线 · 待 Unity 连接" }
            return "未启动"
        }()

        let subtitleText: String = {
            if !state.unityMcpMessage.isEmpty { return state.unityMcpMessage }
            var parts: [String] = []
            parts.append(autoEnabled ? "重开自启自连已开启" : "重开自启未开启（点右侧一键开启）")
            if !registeredLabels.isEmpty {
                parts.append("已部署：\(registeredLabels.joined(separator: " / "))")
            }
            return parts.joined(separator: " · ")
        }()

        return HIGSettingRow(
            icon: "cable.connector.horizontal",
            iconColor: connected ? .green : (serverUp ? .orange : .secondary),
            title: "Unity MCP 桥接（\(titleState)）",
            subtitle: subtitleText
        ) {
            HStack(spacing: 6) {
                Button {
                    state.ensureUnityMcp()
                } label: {
                    if state.unityMcpBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(connected && autoEnabled ? "复检" : "拉起自连")
                    }
                }
                .controlSize(.small)
                .disabled(state.unityMcpBusy)
                .fixedSize()
                .help("开启工程 UserSettings/tz-unity-mcp.json 自动连接并确保 McpServer.dll 在线")

                Menu("部署") {
                    ForEach(st?.deployments ?? []) { item in
                        Button {
                            state.deployUnityMcp(targets: [item.id])
                        } label: {
                            Label(
                                item.registered ? "\(item.label)（已部署）" : "部署到 \(item.label)",
                                systemImage: item.registered ? "checkmark.circle.fill" : "plus.circle"
                            )
                        }
                    }
                    Divider()
                    Button("全部目标一键部署") {
                        state.deployUnityMcp(targets: ["all"])
                    }
                    if serverUp {
                        Divider()
                        Button("停止 MCP 服务", role: .destructive) {
                            state.stopUnityMcp()
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(state.unityMcpBusy)
            }
        }
    }
}

// MARK: - Watchdog

struct WatchdogCard: View {
    @EnvironmentObject var state: AppState

    private var running: Bool { state.watchdogStatus.running }

    var body: some View {
        Card(title: "卡死监控", icon: "waveform.path.ecg") {
            Toggle("", isOn: Binding(
                get: { running },
                set: { $0 ? state.activateWatchdog() : state.deactivateWatchdog() }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .tint(.green)
            .disabled(state.busy.contains(.watchdog))
        } content: {
            HStack(spacing: 6) {
                StatusDot(on: running, pulsing: true)
                Text(running ? "运行中" : "未运行")
                    .font(.system(size: 13, weight: .medium))
                if let pid = state.watchdogStatus.pid {
                    Pill(text: "pid \(pid)")
                }
                Spacer()
            }

            Text("Unity 心跳超过 12 秒没更新时，自动抓快照并结束 Editor，避免整机被 GPU 拖死。")
                .font(Theme.TypeStyle.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let evt = state.lastKillEvent {
                Divider().padding(.vertical, 2)
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Date().timeIntervalSince(evt.date) < 300 ? Color.red : Color.orange)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("上次拦截 \(Self.relative(evt.date))")
                            .font(.system(size: 11, weight: .medium))
                        Text(evt.reason)
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                }
            }

            if state.pathsDriftedFromRunningWatchdog {
                Notice(icon: "exclamationmark.triangle.fill", color: .orange,
                       text: "工程或 Unity 路径已改，正在运行的监控还是旧配置。关掉再开一次即可生效。")
            }
            if !state.watchdogLastError.isEmpty {
                Notice(icon: "xmark.octagon.fill", color: .red, text: state.watchdogLastError)
            }
            Spacer(minLength: 0)
        }
    }

    static func relative(_ date: Date) -> String {
        let s = Int(Date().timeIntervalSince(date))
        if s < 60 { return "\(s) 秒前" }
        if s < 3600 { return "\(s / 60) 分钟前" }
        if s < 86400 { return "\(s / 3600) 小时前" }
        return "\(s / 86400) 天前"
    }
}

// MARK: - Unity 进程

struct UnityProcessCard: View {
    @EnvironmentObject var state: AppState
    @State private var confirmKill: UnityProcess.Kind? = nil

    private var snap: UnityProcessSnapshot { state.unityProcesses }

    var body: some View {
        Card(title: "Unity 进程", icon: "cube.transparent") {
            MiniButton(icon: "arrow.clockwise", help: "刷新") { state.refreshProcessList() }
        } content: {
            processRow(label: "Editor", on: snap.editorRunning, detail: editorDetail, kind: .editor)
            processRow(label: "Hub", on: snap.hubRunning,
                       detail: snap.hubs.first.map { "pid \($0.pid)" } ?? "未运行", kind: .hub)
            HStack(spacing: 6) {
                Image(systemName: "gearshape.2")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(snap.workers.isEmpty ? "无导入进程" : "导入进程 \(snap.workers.count) 个")
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.leading, 2)
            Text("结束前会先异步保存诊断快照。")
                .font(Theme.TypeStyle.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .confirmationDialog(
            confirmKill == .hub ? "结束 Unity Hub？" : "结束 Unity Editor？",
            isPresented: Binding(get: { confirmKill != nil }, set: { if !$0 { confirmKill = nil } }),
            titleVisibility: .visible
        ) {
            Button("结束", role: .destructive) {
                if confirmKill == .hub { state.killUnityHub() } else { state.killUnityEditor() }
                confirmKill = nil
            }
            Button("取消", role: .cancel) { confirmKill = nil }
        } message: {
            Text(confirmKill == .hub ? "Hub 会被强制退出。" : "未保存的场景和资源改动会丢失。会先保存诊断快照。")
        }
    }

    private var editorDetail: String {
        guard let e = snap.editors.first else { return "未运行" }
        let more = snap.editors.count > 1 ? " +\(snap.editors.count - 1)" : ""
        if let name = e.projectName { return "pid \(e.pid)\(more) · \(name)" }
        return "pid \(e.pid)\(more)"
    }

    @ViewBuilder
    private func processRow(label: String, on: Bool, detail: String, kind: UnityProcess.Kind) -> some View {
        HStack(spacing: 8) {
            StatusDot(on: on, size: 8)
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 44, alignment: .leading)
            Text(detail)
                .font(Theme.mono)
                .foregroundStyle(on ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 6)
            DangerButton(title: "结束", systemImage: "xmark", enabled: on) {
                confirmKill = kind
            }
        }
    }
}

// MARK: - 监控日志（可折叠渐进披露）

struct LogCard: View {
    @EnvironmentObject var state: AppState
    @State private var expanded = false

    /// 合并续行：manual kill 会把多个 pid 打在后续行里（纯数字），并回上一条
    private var lines: [String] {
        var out: [String] = []
        for raw in state.watchdogLogTail.split(separator: "\n", omittingEmptySubsequences: true) {
            let l = String(raw).trimmingCharacters(in: .whitespaces)
            if !l.hasPrefix("["), !out.isEmpty, l.allSatisfy({ $0.isNumber || $0 == " " || $0 == "," }) {
                out[out.count - 1] += ", " + l
            } else if l.contains("Operation not permitted") {
                continue
            } else {
                out.append(l)
            }
        }
        return out
    }

    private var hasRecentIncident: Bool {
        if !state.watchdogLastError.isEmpty { return true }
        if let evt = state.lastKillEvent, Date().timeIntervalSince(evt.date) < 300 { return true }
        return false
    }

    var body: some View {
        Card(title: "监控日志", icon: "text.alignleft",
             subtitle: lines.isEmpty ? "暂无日志" : "最近 \(lines.count) 行") {
            HStack(spacing: 4) {
                if expanded {
                    MiniButton(icon: "doc.on.doc", help: "复制全部") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(state.watchdogLogTail, forType: .string)
                    }
                    MiniButton(icon: "folder", help: "在 Finder 中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([AppPaths.watchdogLog])
                    }
                    MiniButton(icon: "arrow.clockwise", help: "刷新") { state.refreshWatchdog() }
                }
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        expanded.toggle()
                    }
                } label: {
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(HIGIconButtonStyle())
                .foregroundStyle(.secondary)
                .help(expanded ? "收起日志" : "展开完整日志")
            }
        } content: {
            if expanded {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            if lines.isEmpty {
                                Text("（暂无日志）")
                                    .font(Theme.mono)
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                LogLine(line: line).id(idx)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 190)
                    .background(Theme.wellBackground)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                            .strokeBorder(Theme.border, lineWidth: 1)
                    )
                    .onChange(of: lines.count) {
                        if let last = lines.indices.last { proxy.scrollTo(last, anchor: .bottom) }
                    }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                            if let last = lines.indices.last { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    if let last = lines.last {
                        LogLine(line: last)
                    } else {
                        Text("（暂无最近事件）")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .higHoverCard(cornerRadius: Theme.Metric.innerRadius, baseFill: Theme.wellBackground)
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        expanded = true
                    }
                }
            }
        }
        .onAppear {
            if hasRecentIncident {
                expanded = true
            }
        }
    }
}

/// 一行日志：时间戳淡显，kill 标红，启停用强调色
struct LogLine: View {
    let line: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let (ts, msg) = parts {
                Text(ts)
                    .font(Theme.monoSmall)
                    .foregroundStyle(.tertiary)
                Text(msg)
                    .font(Theme.mono)
                    .foregroundStyle(color(for: msg))
            } else {
                Text(line)
                    .font(Theme.mono)
                    .foregroundStyle(.secondary)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var parts: (String, String)? {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let ts = String(line[line.index(after: line.startIndex)..<close])
        let short = ts.count >= 19 ? String(ts.dropFirst(5)) : ts
        let msg = line[line.index(after: close)...].trimmingCharacters(in: .whitespaces)
        return (short, msg)
    }

    private func color(for msg: String) -> Color {
        let m = msg.lowercased()
        if m.contains("skip") || m.contains("edit mode") { return .secondary }
        if m.contains("freeze") || m.contains("frozen") { return .red }
        if m.contains("kill") { return .red }
        if m.contains("error") || m.contains("warn") { return .orange }
        if m.contains("started") || m.contains("stopped") { return .accentColor }
        return .primary
    }
}

// MARK: - 提示条

struct Notice: View {
    let icon: String
    let color: Color
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(color)
                .padding(.top, 1)
            Text(text)
                .font(Theme.TypeStyle.caption)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(color.opacity(0.10)))
    }
}

// MARK: - 跨页顶部更新横幅

private struct GlobalUpdateBanner: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        switch state.updateStatus {
        case .available(let version, let url) where state.dismissedUpdateBannerVersion != version:
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("发现新版本 v\(version)（当前 v\(Updater.currentVersion())）")
                    .font(.system(size: 12, weight: .medium))
                if Updater.isAppTranslocated() {
                    Text("请先将 App 拖入 /Applications/ 后再应用内更新")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 8)
                Button("立即更新") {
                    state.downloadAndInstallUpdate(version: version, url: url)
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)
                .disabled(Updater.isAppTranslocated())

                Button("稍后") {
                    state.dismissedUpdateBannerVersion = version
                }
                .controlSize(.small)
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.10))
            .overlay(alignment: .bottom) { Divider() }

        case .downloading, .installing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(state.updateStatus == .installing ? "正在安装更新并重启 Helper…" : "正在下载新版本安装包…")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.08))
            .overlay(alignment: .bottom) { Divider() }

        default:
            EmptyView()
        }
    }
}

// MARK: - 更新徽标

struct UpdateBadge: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        HStack(spacing: 6) {
            switch state.updateStatus {
            case .checking:
                ProgressView().controlSize(.mini)
                Text("检查更新…").font(.system(size: 11)).foregroundStyle(.secondary)
            case .available(let version, let url):
                Button {
                    state.downloadAndInstallUpdate(version: version, url: url)
                } label: {
                    Label("更新到 v\(version)", systemImage: "arrow.down.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)
                .disabled(Updater.isAppTranslocated())
            case .downloading:
                ProgressView().controlSize(.mini)
                Text("下载中…").font(.system(size: 11)).foregroundStyle(.secondary)
            case .installing:
                ProgressView().controlSize(.mini)
                Text("安装中…").font(.system(size: 11)).foregroundStyle(.secondary)
            case .error(let msg):
                Button { state.checkForUpdates() } label: {
                    Label("更新检查失败", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
                .buttonStyle(HIGIconButtonStyle())
                .help("\(msg)\n点击重试")
            default:
                Button { state.checkForUpdates() } label: {
                    Text("v\(Updater.currentVersion())")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(HIGIconButtonStyle())
                .help(state.updateStatus == .upToDate ? "已是最新 · 点击重新检查" : "点击检查更新")
            }
        }
    }
}
