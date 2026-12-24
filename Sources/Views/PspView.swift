import SwiftUI
import AppKit

// MARK: - Window Pin Bridge (for standalone PSP window)

private struct PspFloatWindowAccessor: NSViewRepresentable {
    let alwaysOnTop: Bool

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            if let w = view?.window { apply(w) }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            if let w = nsView?.window { apply(w) }
        }
    }

    private func apply(_ win: NSWindow) {
        let level: NSWindow.Level = alwaysOnTop ? .floating : .normal
        if win.level != level { win.level = level }
    }
}

// MARK: - Module Tabs

private enum PspTab: String, CaseIterable, Identifiable, Hashable {
    case ops = "服务与资源"
    case version = "版本更新"
    case actorTime = "角色与时间"
    case terminal = "终端命令"
    var id: String { rawValue }
}

private enum PspVersionFilter: String, CaseIterable, Identifiable, Hashable {
    case all = "全部"
    case trunk = "Trunk"
    case branch = "Branch"
    case res = "Res"
    var id: String { rawValue }
}

private struct PspDangerAction: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmLabel: String
    let execute: () -> Void
}

// MARK: - Main PSP Workbench View

struct PspView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    let isFloatingWindow: Bool

    init(isFloatingWindow: Bool = false) {
        self.isFloatingWindow = isFloatingWindow
    }

    var body: some View {
        PspContentView(
            store: state.pspStore,
            workspaceRoot: state.resolvedWorkspaceRoot(),
            isFloatingWindow: isFloatingWindow,
            onOpenFloat: { openWindow(id: "psp-float") }
        )
    }
}

private struct PspContentView: View {
    @ObservedObject var store: PspStore
    let workspaceRoot: String
    let isFloatingWindow: Bool
    let onOpenFloat: () -> Void

    @State private var activeTab: PspTab = .ops
    @State private var visitedTabs: Set<PspTab> = [.ops]
    @State private var showRawVersionDetail: Bool = false
    @State private var showServerPopover: Bool = false
    @State private var serverSearch: String = ""

    // Upload options
    @State private var skipSchemaCheck: Bool = false
    @State private var forceAllUpload: Bool = false

    // Version tab state
    @State private var versionFilter: PspVersionFilter = .all
    @State private var versionSearch: String = ""
    @State private var selectedVersion: String = ""

    // Actor & Time tab state
    @State private var selectedActor: String = ""
    @State private var selectedDump: String = ""
    @State private var startupTimeInput: String = ""
    @State private var logBackupName: String = ""

    // Terminal tab state
    @State private var execScript: String = ""

    // Parameter prompt sheet for ButtonCfg commands needing {cmd_para}
    @State private var pendingParaButton: PspButtonSpec? = nil
    @State private var cmdParaInput: String = ""

    // Unified danger confirmation alert
    @State private var pendingDanger: PspDangerAction? = nil

    private var headerSubtitle: String {
        guard let srv = store.selectedServer else {
            return store.config?.psp_dir_exists == false
                ? "未在工作区找到 client/dev/design/tools/psp_cs"
                : "选择服务器后可连接锁服、上传差异资源或更新版本"
        }
        let stLabel = store.serviceStateLabel
        let lockLabel: String
        if store.isLocked {
            lockLabel = "已锁服"
        } else if !store.lockOwner.isEmpty {
            lockLabel = "已被 \(store.lockOwner) 锁定"
        } else {
            lockLabel = "未锁服"
        }
        var parts = [srv.name, srv.shortAddress, stLabel, lockLabel]
        if !store.serverVersionSummary.isEmpty {
            parts.append(store.serverVersionSummary)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HIGPageHeader(
                title: "PSP 服务器版本",
                subtitle: headerSubtitle,
                icon: "shippingbox.fill",
                iconColor: .teal
            ) {
                HStack(spacing: 8) {
                    // Searchable Server Selector Popover
                    Button {
                        showServerPopover.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            StatusDot(on: store.isConnected, size: 6)
                            Text(store.selectedServerName.isEmpty ? "选择服务器…" : store.selectedServerName)
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: 210)
                    }
                    .controlSize(.small)
                    .popover(isPresented: $showServerPopover, arrowEdge: .bottom) {
                        serverPickerPopover
                    }

                    Button {
                        Task { await store.connectAndStatus(workspace: workspaceRoot, lock: true) }
                    } label: {
                        if store.isRunning && store.currentTaskTitle.contains("连接") {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(store.isConnected ? "重连锁服" : "连接并锁服", systemImage: "lock.shield")
                                .font(.system(size: 11))
                        }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(store.selectedServerName.isEmpty || store.isRunning)

                    Button {
                        Task { await store.connectAndStatus(workspace: workspaceRoot, lock: false) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(HIGIconButtonStyle())
                    .disabled(store.selectedServerName.isEmpty || store.isRunning)
                    .help("刷新服务器状态与版本信息")

                    if isFloatingWindow {
                        Button {
                            store.alwaysOnTop.toggle()
                        } label: {
                            Image(systemName: store.alwaysOnTop ? "pin.fill" : "pin")
                                .font(.system(size: 11))
                                .foregroundStyle(store.alwaysOnTop ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(HIGIconButtonStyle())
                        .help(store.alwaysOnTop ? "取消置顶" : "窗口置顶")
                    } else {
                        Button {
                            onOpenFloat()
                        } label: {
                            Label("独立窗", systemImage: "macwindow.on.rectangle")
                                .font(.system(size: 11))
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .help("打开独立 PSP 服务器版本窗口（支持置顶）")
                    }

                    Button {
                        store.showLogDrawer.toggle()
                    } label: {
                        Image(systemName: store.showLogDrawer ? "terminal.fill" : "terminal")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(HIGIconButtonStyle())
                    .help(store.showLogDrawer ? "收起执行日志" : "展开执行日志")
                }
            }

            // Status & Tab Strip
            HStack(spacing: 10) {
                HIGSegmentBar(
                    items: PspTab.allCases,
                    selection: $activeTab,
                    title: { $0.rawValue }
                )

                Spacer(minLength: 6)

                statusSummaryPills
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            .background(Theme.headerBackground.opacity(0.6))

            Divider()

            // Partial-stopped critical warning banner (explicit red alert)
            if store.isServicePartial {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.red)
                    Text(
                        store.stoppedServices.isEmpty
                            ? "检测到部分服务进程未运行（stopped），客户端可能无法登录，请排查进程日志。"
                            : "部分服务进程未运行（\(store.stoppedServices.count) 个）：\(store.stoppedServices.joined(separator: "、")) — 请排查日志或执行配表检查"
                    )
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(Color.red)
                    .textSelection(.enabled)
                    .lineLimit(2)
                    Spacer()
                    Button("刷新状态") {
                        Task { await store.connectAndStatus(workspace: workspaceRoot, lock: false) }
                    }
                    .controlSize(.mini)
                    .disabled(store.isRunning)
                }
                .padding(.horizontal, Theme.Metric.windowPad)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.12))
                Divider()
            }

            // Inline Notice Bar
            if let msg = store.noticeMessage, !msg.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: store.noticeIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(store.noticeIsError ? Color.orange : Color.green)
                    Text(msg)
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(store.noticeIsError ? Color.primary : Color.green)
                        .lineLimit(2)
                    Spacer()
                    if msg.contains("本地网络") {
                        Button("打开本地网络设置") {
                            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                                NSWorkspace.shared.open(u)
                            }
                        }
                        .controlSize(.mini)
                    }
                    Button("关闭") { store.noticeMessage = nil }
                        .controlSize(.mini)
                }
                .padding(.horizontal, Theme.Metric.windowPad)
                .padding(.vertical, 6)
                .background((store.noticeIsError ? Color.orange : Color.green).opacity(0.10))
                Divider()
            }

            VSplitView {
                ZStack {
                    ForEach(PspTab.allCases) { tab in
                        if visitedTabs.contains(tab) || activeTab == tab {
                            let isActive = (activeTab == tab)
                            pspTabView(for: tab)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .opacity(isActive ? 1 : 0)
                                .allowsHitTesting(isActive)
                                .accessibilityHidden(!isActive)
                                .zIndex(isActive ? 1 : 0)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)

                if store.showLogDrawer {
                    PspLogPane(store: store)
                        .frame(minHeight: 120, idealHeight: 185, maxHeight: 340)
                }
            }
        }
        .background(Theme.canvasBackground)
        .background(
            Group {
                if isFloatingWindow {
                    PspFloatWindowAccessor(alwaysOnTop: store.alwaysOnTop)
                }
            }
        )
        .onAppear {
            visitedTabs.insert(activeTab)
            if store.config == nil && !store.loadingConfig {
                Task { await store.loadConfig(workspace: workspaceRoot) }
            }
            if startupTimeInput.isEmpty {
                startupTimeInput = Self.formattedNow()
            }
        }
        .onChange(of: activeTab) { _, newTab in
            visitedTabs.insert(newTab)
            if newTab == .version {
                Task { await store.ensureFreshVersions(workspace: workspaceRoot) }
            }
        }
        .onChange(of: store.selectedServerName) { _, _ in
            if activeTab == .version {
                selectedVersion = ""
                Task { await store.ensureFreshVersions(workspace: workspaceRoot) }
            }
        }
        .sheet(item: $pendingParaButton) { btn in
            parameterPromptSheet(for: btn)
        }
        .alert(
            pendingDanger?.title ?? "确认操作",
            isPresented: Binding(
                get: { pendingDanger != nil },
                set: { if !$0 { pendingDanger = nil } }
            )
        ) {
            if let act = pendingDanger {
                Button(act.confirmLabel, role: .destructive) {
                    let fn = act.execute
                    pendingDanger = nil
                    fn()
                }
            }
            Button("取消", role: .cancel) { pendingDanger = nil }
        } message: {
            Text(pendingDanger?.message ?? "")
        }
    }

    // MARK: - Status Pills

    @ViewBuilder
    private var statusSummaryPills: some View {
        HStack(spacing: 6) {
            if store.serviceState == "running" {
                Pill(text: "服务运行中", color: .green)
            } else if store.serviceState == "partial" {
                Pill(
                    text: store.stoppedServices.isEmpty ? "部分进程异常" : "进程异常：\(store.stoppedServicesSummary)",
                    color: .red
                )
                .help(
                    store.stoppedServices.isEmpty
                        ? "存在未运行的服务器进程，请刷新或查看原始状态"
                        : "未运行进程（\(store.stoppedServices.count) 个）：\n\(store.stoppedServices.joined(separator: "\n"))"
                )
            } else if store.serviceState == "stopped" {
                Pill(text: "服务已停止", color: .orange)
            } else if store.isConnected {
                Pill(text: "已连 SSH", color: .blue)
            } else {
                Pill(text: "未连接", color: .secondary)
            }

            if store.isLocked {
                Pill(text: "已锁服 · 自动续期", color: .teal)
                    .help(store.lockMessage.isEmpty ? "每 15 秒自动续期 30 秒服务端租约" : store.lockMessage)
            } else if !store.lockOwner.isEmpty {
                Pill(text: "已被 \(store.lockOwner) 锁定", color: .red)
                    .help(store.lockMessage)
            } else if store.isConnected {
                Pill(text: "未锁服", color: .orange)
                    .help(store.lockMessage.isEmpty ? "当前未持有服务器锁，可点击右上角「重连锁服」" : store.lockMessage)
            }

            if !store.serverVersionSummary.isEmpty {
                let ver = store.serverVersionSummary
                Pill(text: ver.count > 48 ? String(ver.prefix(48)) + "…" : ver, color: .indigo)
                    .help(store.status?.version_raw ?? ver)
            } else if let localVer = store.config?.cur_version, !localVer.isEmpty {
                Pill(text: "本地 \(localVer)", color: .secondary)
                    .help("来自本地 version.cnf 的 cur_version")
            }
        }
    }

    @ViewBuilder
    private func pspTabView(for tab: PspTab) -> some View {
        switch tab {
        case .ops: opsWorkspace
        case .version: versionWorkspace
        case .actorTime: actorAndTimeWorkspace
        case .terminal: terminalWorkspace
        }
    }

    // MARK: - Current Server Version Card / Banner

    @ViewBuilder
    private var serverVersionCard: some View {
        if let snap = store.status {
            let vi = snap.version_info
            let summary = store.serverVersionSummary
            let localCur = snap.local_cur_version.isEmpty ? (store.config?.cur_version ?? "") : snap.local_cur_version
            let localCommit = store.localContentCommit

            Card(
                title: "当前服务器版本",
                icon: "tag.fill",
                subtitle: summary.isEmpty ? "已连接 \(snap.server)（暂无版本输出）" : summary
            ) {
                HStack(spacing: 6) {
                    if let matched = store.serverCommitMatchesLocal {
                        Pill(
                            text: matched ? "与本地 Commit 一致 (\(localCommit))" : "与本地 Commit 不一致（本地 \(localCommit)）",
                            color: matched ? .green : .orange
                        )
                    } else if !localCommit.isEmpty {
                        Pill(text: "本地 Commit \(localCommit)", color: .secondary)
                    }
                    if !localCur.isEmpty {
                        Pill(text: "本地 version.cnf \(localCur)", color: .secondary)
                    }
                }
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    if let vi, vi.hasAnyField {
                        HStack(spacing: 8) {
                            if let b = vi.branch, !b.isEmpty {
                                Pill(text: "分支 \(b)", color: .blue)
                            }
                            if let bt = vi.build_type_short, !bt.isEmpty {
                                Pill(text: bt, color: bt == "REL" ? .green : .indigo)
                            }
                            if let cl = vi.cl, !cl.isEmpty {
                                Pill(text: "CL \(cl)\(vi.cl_modified == true ? " (含本地修改)" : "")", color: .purple)
                            }
                            if let dt = vi.datetime, !dt.isEmpty {
                                HStack(spacing: 4) {
                                    Image(systemName: "clock")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                    Text(dt)
                                        .font(Theme.monoSmall)
                                        .textSelection(.enabled)
                                }
                            }
                            if let cs = vi.commit_short, !cs.isEmpty {
                                HStack(spacing: 4) {
                                    Image(systemName: "number")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                    Text(cs)
                                        .font(Theme.monoSmall)
                                        .textSelection(.enabled)
                                        .help(vi.commit ?? cs)
                                }
                            }
                            Spacer()
                        }

                        if !(vi.relfile ?? "").isEmpty || !(vi.res_file ?? "").isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                if let rf = vi.relfile, !rf.isEmpty {
                                    HStack(spacing: 6) {
                                        Text("服务包")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 44, alignment: .leading)
                                        Text(rf)
                                            .font(Theme.monoSmall)
                                            .textSelection(.enabled)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                if let resf = vi.res_file, !resf.isEmpty {
                                    HStack(spacing: 6) {
                                        Text("资源包")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 44, alignment: .leading)
                                        Text(resf)
                                            .font(Theme.monoSmall)
                                            .textSelection(.enabled)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.wellBackground)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                        }
                    }

                    if !snap.version_raw.isEmpty {
                        DisclosureGroup("查看原始 print-version 输出", isExpanded: $showRawVersionDetail) {
                            Text(snap.version_raw)
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(Theme.wellBackground)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: "tag")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("当前服务器版本：尚未连接（点击右上角「连接并锁服」或刷新按钮读取服务器分支、CL 与包体版本）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                if !store.localContentCommit.isEmpty {
                    Pill(text: "本地 Commit \(store.localContentCommit)", color: .secondary)
                }
                if let localVer = store.config?.cur_version, !localVer.isEmpty {
                    Pill(text: "本地 \(localVer)", color: .secondary)
                }
            }
            .padding(.horizontal, Theme.Metric.cardPad)
            .padding(.vertical, 9)
            .background(Theme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous)
                    .strokeBorder(Theme.border, lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var compactServerVersionBar: some View {
        if let snap = store.status {
            let vi = snap.version_info
            HStack(spacing: 8) {
                Image(systemName: "tag.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.indigo)
                Text("当前服务器：")
                    .font(.system(size: 11.5, weight: .semibold))
                if !store.serverVersionSummary.isEmpty {
                    Text(store.serverVersionSummary)
                        .font(Theme.monoSmall)
                        .fontWeight(.semibold)
                        .textSelection(.enabled)
                } else {
                    Text("未知版本")
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                }
                if let matched = store.serverCommitMatchesLocal {
                    Pill(
                        text: matched ? "匹配本地 \(store.localContentCommit)" : "本地 \(store.localContentCommit)",
                        color: matched ? .green : .orange
                    )
                }
                if let rf = vi?.relfile, !rf.isEmpty {
                    Text(rf)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer()
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 7)
            .background(Color.indigo.opacity(0.06))
            Divider()
        }
    }

    // MARK: - Server Picker Popover

    private var serverPickerPopover: some View {
        let allServers = store.config?.servers ?? []
        let q = serverSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = allServers.filter {
            q.isEmpty || $0.name.lowercased().contains(q) || $0.ssh_ip.contains(q) || "\($0.service_port)".contains(q)
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("选择目标服务器（\(allServers.count)）")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if store.isConnected {
                    Button("断开 SSH") {
                        showServerPopover = false
                        Task { await store.disconnect(workspace: workspaceRoot) }
                    }
                    .controlSize(.mini)
                }
                Button("重载 XML") {
                    Task { await store.loadConfig(workspace: workspaceRoot) }
                }
                .controlSize(.mini)
            }

            HIGSearchField(prompt: "搜索服名、策划名或端口…", text: $serverSearch)

            if filtered.isEmpty {
                Text("无匹配服务器（请检查工作区 Server.xml）")
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(filtered) { srv in
                            let selected = srv.name == store.selectedServerName
                            HStack(spacing: 8) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "server.rack")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(srv.name)
                                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                                        .lineLimit(1)
                                    Text("\(srv.ssh_user)@\(srv.ssh_ip) · \(srv.ssh_home)")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                                if srv.service_port > 0 {
                                    Pill(text: ":\(srv.service_port)", color: .secondary)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .higHoverRow(selected: selected, cornerRadius: 6, paintSelected: true)
                            .onTapGesture {
                                showServerPopover = false
                                Task { await store.switchServer(to: srv.name, workspace: workspaceRoot) }
                            }
                        }
                    }
                }
                .frame(height: 300)
            }
        }
        .padding(12)
        .frame(width: 420)
    }

    // MARK: - Tab 1: 服务与资源

    private var opsWorkspace: some View {
        ScrollView {
            VStack(spacing: Theme.Metric.gap) {
                serverVersionCard

                HStack(alignment: .top, spacing: Theme.Metric.gap) {
                    // Service Control Card
                    Card(title: "服务启停控制", icon: "power", subtitle: "常规启停会轮询等待进程到位") {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Button {
                                    Task { await store.runServiceAction(workspace: workspaceRoot, action: "start", label: "启动服务") }
                                } label: {
                                    Label("启动服务", systemImage: "play.fill")
                                }
                                .buttonStyle(HIGProminentButtonStyle())
                                .tint(.green)
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Button {
                                    Task { await store.runServiceAction(workspace: workspaceRoot, action: "stop", label: "停止服务") }
                                } label: {
                                    Label("停止服务", systemImage: "stop.fill")
                                }
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Spacer()
                            }

                            Divider()

                            HStack(spacing: 8) {
                                DangerButton(
                                    title: "暴力重启",
                                    systemImage: "bolt.arrow.trianglehead.2.clockwise.rotate.90",
                                    enabled: !store.selectedServerName.isEmpty && !store.isRunning
                                ) {
                                    pendingDanger = PspDangerAction(
                                        title: "确认暴力重启服务？",
                                        message: "将直接杀掉 \(store.selectedServerName) 当前进程并重新拉起（force-restart），未落盘数据可能丢失。",
                                        confirmLabel: "暴力重启"
                                    ) {
                                        Task { await store.runServiceAction(workspace: workspaceRoot, action: "force-restart", label: "暴力重启") }
                                    }
                                }

                                DangerButton(
                                    title: "暴力停止",
                                    systemImage: "xmark.octagon.fill",
                                    enabled: !store.selectedServerName.isEmpty && !store.isRunning
                                ) {
                                    pendingDanger = PspDangerAction(
                                        title: "确认暴力停止服务？",
                                        message: "将直接强杀 \(store.selectedServerName) 服务端进程（force-stop）。",
                                        confirmLabel: "暴力停止"
                                    ) {
                                        Task { await store.runServiceAction(workspace: workspaceRoot, action: "force-stop", label: "暴力停止") }
                                    }
                                }

                                Spacer()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)

                    // Resource Upload & Pack Card
                    Card(
                        title: "资源差异上传与打包",
                        icon: "arrow.up.doc.fill",
                        subtitle: "自动地形合并 → 结构校验 → MD5 增量上传 → 配表检查"
                    ) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 8) {
                                Button {
                                    Task {
                                        await store.runUpload(
                                            workspace: workspaceRoot,
                                            mode: "reload",
                                            skipSchemaCheck: skipSchemaCheck,
                                            forceAll: forceAllUpload
                                        )
                                    }
                                } label: {
                                    Label("上传并热更", systemImage: "arrow.up.circle.fill")
                                }
                                .buttonStyle(HIGProminentButtonStyle())
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Button {
                                    Task {
                                        await store.runUpload(
                                            workspace: workspaceRoot,
                                            mode: "restart",
                                            skipSchemaCheck: skipSchemaCheck,
                                            forceAll: forceAllUpload
                                        )
                                    }
                                } label: {
                                    Label("上传并重启", systemImage: "arrow.triangle.2.circlepath")
                                }
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Button("仅上传") {
                                    Task {
                                        await store.runUpload(
                                            workspace: workspaceRoot,
                                            mode: "only",
                                            skipSchemaCheck: skipSchemaCheck,
                                            forceAll: forceAllUpload
                                        )
                                    }
                                }
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Spacer()
                            }

                            HStack(spacing: 14) {
                                Toggle("跳过 DataMap/server.xml 校验", isOn: $skipSchemaCheck)
                                    .toggleStyle(.checkbox)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                Toggle("跳过 MD5 强制全量上传", isOn: $forceAllUpload)
                                    .toggleStyle(.checkbox)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }

                            Divider()

                            HStack(spacing: 8) {
                                Button {
                                    Task { await store.runCommand(workspace: workspaceRoot, name: "res_check", title: "服务器配表检查") }
                                } label: {
                                    Label("配表检查", systemImage: "checkmark.shield")
                                }
                                .controlSize(.small)
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Button {
                                    Task { await store.runCombineRes(workspace: workspaceRoot, force: true) }
                                } label: {
                                    Label("合并本地地形", systemImage: "map")
                                }
                                .controlSize(.small)
                                .disabled(workspaceRoot.isEmpty || store.isRunning)

                                Button("打包资源") {
                                    Task { await store.runCommand(workspace: workspaceRoot, name: "pack_resource", title: "打包服务器资源") }
                                }
                                .controlSize(.small)
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Button("带版本号打包") {
                                    Task {
                                        await store.runCommand(
                                            workspace: workspaceRoot,
                                            name: "pack_resource_with_version",
                                            para: store.config?.cur_version ?? "",
                                            title: "按 version.cnf 打包资源"
                                        )
                                    }
                                }
                                .controlSize(.small)
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)
                                .help("使用本地 version.cnf 中的 cur_version：\(store.config?.cur_version ?? "未读到")")

                                Spacer()
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }

                // Dynamic ButtonCfg.xml Quick Commands Card
                Card(
                    title: "快捷日志与常用命令",
                    icon: "bolt.horizontal.fill",
                    subtitle: "自动同步自工作区 ButtonCfg.xml / Command.xml（带参数图标会弹出输入框）"
                ) {
                    if store.buttonsByRow.isEmpty {
                        Text("未加载到 ButtonCfg.xml 命令按钮，请检查工作区路径。")
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(store.buttonsByRow, id: \.row) { grp in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(grp.row == 1 ? "日志查看" : (grp.row == 2 ? "带参查询与转换" : "NPC / 状态与自定义提取"))
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                    LazyVGrid(
                                        columns: [GridItem(.adaptive(minimum: 128, maximum: 220), spacing: 7)],
                                        alignment: .leading,
                                        spacing: 7
                                    ) {
                                        ForEach(grp.items) { btn in
                                            Button {
                                                if btn.needs_para {
                                                    cmdParaInput = ""
                                                    pendingParaButton = btn
                                                } else {
                                                    Task {
                                                        await store.runCommand(
                                                            workspace: workspaceRoot,
                                                            name: btn.command,
                                                            title: btn.text
                                                        )
                                                    }
                                                }
                                            } label: {
                                                HStack(spacing: 4) {
                                                    Text(btn.text)
                                                        .lineLimit(1)
                                                    if btn.needs_para {
                                                        Image(systemName: "ellipsis.rectangle")
                                                            .font(.system(size: 9.5))
                                                            .foregroundStyle(.secondary)
                                                    }
                                                }
                                                .frame(maxWidth: .infinity, alignment: .center)
                                            }
                                            .controlSize(.small)
                                            .disabled(store.selectedServerName.isEmpty || store.isRunning)
                                        }
                                    }
                                }
                                if grp.row != store.buttonsByRow.last?.row {
                                    Divider()
                                }
                            }
                        }
                    }
                }
            }
            .padding(Theme.Metric.windowPad)
        }
    }

    // MARK: - Tab 2: 版本更新

    private var versionWorkspace: some View {
        let q = versionSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = store.versions.filter { item in
            if versionFilter != .all && item.category != versionFilter.rawValue.lowercased() {
                return false
            }
            if !q.isEmpty && !item.name.lowercased().contains(q) {
                return false
            }
            return true
        }

        return VStack(spacing: 0) {
            compactServerVersionBar

            HStack(spacing: 8) {
                HIGSearchField(prompt: "搜索版本号…", text: $versionSearch)
                    .frame(maxWidth: 260)

                HIGSegmentBar(
                    items: PspVersionFilter.allCases,
                    selection: $versionFilter,
                    title: { $0.rawValue }
                )

                Spacer()

                if let fetchedAt = store.versionsFetchedAt {
                    Text("上次刷新 \(Self.formatTimeHMS(fetchedAt))")
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)
                }

                Button {
                    Task { await store.fetchVersions(workspace: workspaceRoot) }
                } label: {
                    if store.loadingVersions {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("拉取可选版本", systemImage: "arrow.clockwise")
                    }
                }
                .controlSize(.small)
                .disabled(store.selectedServerName.isEmpty || store.loadingVersions || store.isRunning)
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 9)

            Divider()

            if filtered.isEmpty {
                HIGEmptyState(
                    icon: "shippingbox",
                    title: store.versions.isEmpty ? "尚未拉取服务器可选版本" : "没有匹配的版本",
                    caption: store.versions.isEmpty
                        ? "点击右上角「拉取可选版本」（./list_version g9），选中版本后可执行不删档/删档/自动上传更新。"
                        : "请调整搜索关键词或切换 Trunk / Branch / Res 分类。"
                ) {
                    if store.versions.isEmpty {
                        Button("拉取可选版本") {
                            Task { await store.fetchVersions(workspace: workspaceRoot) }
                        }
                        .buttonStyle(HIGProminentButtonStyle())
                        .disabled(store.selectedServerName.isEmpty || store.loadingVersions || store.isRunning)
                    }
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { item in
                            let selected = selectedVersion == item.name
                            HStack(spacing: 8) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 12))
                                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                                Pill(
                                    text: item.category.uppercased(),
                                    color: item.category == "trunk" ? .blue : (item.category == "res" ? .teal : .purple)
                                )
                                Text(item.name)
                                    .font(Theme.mono)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if store.versionMatchesCurrentServer(item.name) {
                                    Pill(text: "当前运行", color: .indigo)
                                }
                                if store.versionMatchesLocalCommit(item.name) {
                                    Pill(text: "匹配本地 \(store.localContentCommit)", color: .green)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, Theme.Metric.windowPad)
                            .padding(.vertical, 6)
                            .higHoverRow(selected: selected, paintSelected: true)
                            .onTapGesture {
                                selectedVersion = item.name
                            }
                            Divider()
                        }
                    }
                }
            }

            HIGActionFooter {
                if selectedVersion.isEmpty {
                    Text("请在上方选中一个目标版本")
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("目标版本：\(selectedVersion)")
                        .font(Theme.monoSmall)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()

                Button("热更新") {
                    confirmUpgrade(mode: "hot", label: "热更新", dangerText: "将依次热停 scened/world、执行 hot_upgrade 并热启动。")
                }
                .controlSize(.small)
                .disabled(selectedVersion.isEmpty || store.isRunning)

                Button("不删档更新") {
                    confirmUpgrade(mode: "keep", label: "不删档更新", dangerText: "保留数据库与玩家存档，将服务器更新至 \(selectedVersion)（update_ex）。")
                }
                .buttonStyle(HIGProminentButtonStyle())
                .tint(.blue)
                .controlSize(.small)
                .disabled(selectedVersion.isEmpty || store.isRunning)

                DangerButton(
                    title: "删档更新",
                    systemImage: "trash",
                    enabled: !selectedVersion.isEmpty && !store.isRunning
                ) {
                    confirmUpgrade(mode: "wipe", label: "删档更新", dangerText: "将清空 \(store.selectedServerName) 的数据库与所有角色存档，并更新至 \(selectedVersion)！")
                }

                DangerButton(
                    title: "删档+自动上传重启",
                    systemImage: "bolt.fill",
                    enabled: !selectedVersion.isEmpty && !store.isRunning
                ) {
                    confirmUpgrade(mode: "auto", label: "删档并自动上传更新", dangerText: "将先删档更新至 \(selectedVersion)，随后自动合并并上传本地最新资源、配表检查并重启服务！")
                }
            }
        }
    }

    private func confirmUpgrade(mode: String, label: String, dangerText: String) {
        let ver = selectedVersion
        let commit = store.localContentCommit
        var finalMessage = dangerText
        if !commit.isEmpty && !store.versionMatchesLocalCommit(ver) && (mode == "auto" || mode == "wipe") {
            finalMessage = "⚠️ 所选包 commit 与本地 .export-version.json (\(commit)) 不一致，自动上传极可能因 DataMap.xml / server.xml 结构不一致而中断！\n\n\(dangerText)"
        }
        pendingDanger = PspDangerAction(
            title: "确认执行「\(label)」？",
            message: finalMessage,
            confirmLabel: label
        ) {
            Task { await store.runUpgrade(workspace: workspaceRoot, mode: mode, version: ver) }
        }
    }

    private static func formatTimeHMS(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }

    // MARK: - Tab 3: 角色与时间

    private var actorAndTimeWorkspace: some View {
        ScrollView {
            HStack(alignment: .top, spacing: Theme.Metric.gap) {
                // Left: Actor Copy & Paste
                Card(title: "角色存档拷贝与粘贴", icon: "person.2.fill", subtitle: "从本服拷出存档，或把已拷存档粘贴到当前服") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("本服角色（\(store.actors.count)） · 已拷存档（\(store.actorDumps.count)）")
                                .font(Theme.TypeStyle.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                Task { await store.fetchActors(workspace: workspaceRoot) }
                            } label: {
                                if store.loadingActors {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Label("刷新列表", systemImage: "arrow.clockwise")
                                }
                            }
                            .controlSize(.small)
                            .disabled(store.selectedServerName.isEmpty || store.loadingActors || store.isRunning)
                        }

                        Text("1. 本服角色（actor_*）")
                            .font(.system(size: 11, weight: .semibold))
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                if store.actors.isEmpty {
                                    Text("点击「刷新列表」读取本服角色")
                                        .font(Theme.TypeStyle.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(12)
                                } else {
                                    ForEach(store.actors, id: \.self) { a in
                                        HStack {
                                            Text(a)
                                                .font(Theme.monoSmall)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .higHoverRow(selected: selectedActor == a, cornerRadius: 5, paintSelected: true)
                                        .onTapGesture { selectedActor = a }
                                    }
                                }
                            }
                        }
                        .frame(height: 120)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wellBackground))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border, lineWidth: 1))

                        HStack {
                            Spacer()
                            Button("拷贝选中角色") {
                                Task {
                                    await store.runCommand(
                                        workspace: workspaceRoot,
                                        name: "copy_actor",
                                        para: selectedActor,
                                        title: "拷贝角色存档"
                                    )
                                }
                            }
                            .controlSize(.small)
                            .disabled(selectedActor.isEmpty || store.isRunning)
                        }

                        Divider()

                        Text("2. 已拷贝存档（可粘贴到当前服）")
                            .font(.system(size: 11, weight: .semibold))
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                if store.actorDumps.isEmpty {
                                    Text("暂无已拷贝存档")
                                        .font(Theme.TypeStyle.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(12)
                                } else {
                                    ForEach(store.actorDumps, id: \.self) { d in
                                        HStack {
                                            Text(d)
                                                .font(Theme.monoSmall)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .higHoverRow(selected: selectedDump == d, cornerRadius: 5, paintSelected: true)
                                        .onTapGesture { selectedDump = d }
                                    }
                                }
                            }
                        }
                        .frame(height: 120)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wellBackground))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border, lineWidth: 1))

                        HStack {
                            Spacer()
                            Button("粘贴到当前服") {
                                Task {
                                    await store.runCommand(
                                        workspace: workspaceRoot,
                                        name: "paste_actor",
                                        para: selectedDump,
                                        title: "粘贴角色存档"
                                    )
                                }
                            }
                            .buttonStyle(HIGProminentButtonStyle())
                            .controlSize(.small)
                            .disabled(selectedDump.isEmpty || store.isRunning)
                        }
                    }
                }
                .frame(maxWidth: .infinity)

                // Right: Server Time, Log Backup & DB Clear
                VStack(spacing: Theme.Metric.gap) {
                    Card(title: "服务器启动时间", icon: "clock.fill", subtitle: "支持 yyyy-MM-dd HH:mm:ss 或 Unix 时间戳") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                TextField("2026-12-04 12:00:00", text: $startupTimeInput)
                                    .textFieldStyle(.roundedBorder)
                                    .font(Theme.mono)
                                Button("当前时间") {
                                    startupTimeInput = Self.formattedNow()
                                }
                                .controlSize(.small)
                            }
                            HStack(spacing: 8) {
                                Button("设置启动时间") {
                                    let val = startupTimeInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                    let quoted = val.contains(" ") ? "\"\(val)\"" : val
                                    Task {
                                        await store.runCommand(
                                            workspace: workspaceRoot,
                                            name: "set_startup_time",
                                            para: quoted,
                                            title: "修改服务器时间"
                                        )
                                    }
                                }
                                .buttonStyle(HIGProminentButtonStyle())
                                .controlSize(.small)
                                .disabled(startupTimeInput.trimmingCharacters(in: .whitespaces).isEmpty || store.isRunning)

                                Button("恢复真实时间") {
                                    Task {
                                        await store.runCommand(
                                            workspace: workspaceRoot,
                                            name: "clear_startup_time",
                                            title: "恢复服务器真实时间"
                                        )
                                    }
                                }
                                .controlSize(.small)
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Spacer()
                            }
                        }
                    }

                    Card(title: "日志备份与道具错误", icon: "doc.zipper") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                TextField("备份名称（如 bug_1204）", text: $logBackupName)
                                    .textFieldStyle(.roundedBorder)
                                    .font(Theme.mono)
                                Button("压缩备份日志") {
                                    Task {
                                        await store.runCommand(
                                            workspace: workspaceRoot,
                                            name: "compress-log",
                                            para: logBackupName.trimmingCharacters(in: .whitespacesAndNewlines),
                                            title: "备份压缩服务器日志"
                                        )
                                    }
                                }
                                .controlSize(.small)
                                .disabled(logBackupName.trimmingCharacters(in: .whitespaces).isEmpty || store.isRunning)
                            }

                            HStack(spacing: 8) {
                                Button("生成道具错误日志") {
                                    Task {
                                        await store.runCommand(
                                            workspace: workspaceRoot,
                                            name: "gen_item_error",
                                            title: "生成道具错误日志"
                                        )
                                    }
                                }
                                .controlSize(.small)
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)

                                Button("场景错误日志") {
                                    Task {
                                        await store.runCommand(
                                            workspace: workspaceRoot,
                                            name: "scene-error",
                                            title: "查看场景错误日志"
                                        )
                                    }
                                }
                                .controlSize(.small)
                                .disabled(store.selectedServerName.isEmpty || store.isRunning)
                                Spacer()
                            }
                        }
                    }

                    Card(title: "危险数据维护", icon: "exclamationmark.triangle.fill", subtitle: "清库会清空当前私服全部玩家存档") {
                        HStack(spacing: 8) {
                            DangerButton(
                                title: "清空数据库 (clear-db)",
                                systemImage: "trash.fill",
                                enabled: !store.selectedServerName.isEmpty && !store.isRunning
                            ) {
                                pendingDanger = PspDangerAction(
                                    title: "确认清空服务器数据库？",
                                    message: "将对 \(store.selectedServerName) 执行 `pj clear-db`，所有玩家角色与进度将被永久清空！",
                                    confirmLabel: "清空数据库"
                                ) {
                                    Task { await store.runCommand(workspace: workspaceRoot, name: "clear_db", title: "清空数据库") }
                                }
                            }

                            Button("清理远端资源 (clear-res)") {
                                pendingDanger = PspDangerAction(
                                    title: "确认清理远端资源目录？",
                                    message: "将执行 `pj clear-res` 清理服务器远端资源目录。",
                                    confirmLabel: "清理远端资源"
                                ) {
                                    Task { await store.runCommand(workspace: workspaceRoot, name: "clear_res", title: "清理远端资源") }
                                }
                            }
                            .controlSize(.small)
                            .disabled(store.selectedServerName.isEmpty || store.isRunning)

                            Spacer()
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(Theme.Metric.windowPad)
        }
    }

    // MARK: - Tab 4: 终端命令

    private var terminalWorkspace: some View {
        VStack(alignment: .leading, spacing: 10) {
            Card(
                title: "在服务器 home 目录执行 Shell 命令",
                icon: "terminal.fill",
                subtitle: "多行命令自动以 && 串联，所有执行写入本地审计日志"
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    TextEditor(text: $execScript)
                        .font(Theme.mono)
                        .frame(minHeight: 120, maxHeight: 220)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wellBackground))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.borderStrong, lineWidth: 1))

                    HStack(spacing: 8) {
                        Button("填入：pj print-version") { execScript = "pj print-version" }
                            .controlSize(.mini)
                        Button("填入：pj privsvr-option -o status") { execScript = "pj privsvr-option -o status" }
                            .controlSize(.mini)
                        Button("填入：pj design-error") { execScript = "pj design-error" }
                            .controlSize(.mini)

                        Spacer()

                        DangerButton(
                            title: "执行命令",
                            systemImage: "play.fill",
                            enabled: !store.selectedServerName.isEmpty
                                && !execScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                && !store.isRunning
                        ) {
                            let script = execScript
                            pendingDanger = PspDangerAction(
                                title: "确认在服务器执行原始 Shell 命令？",
                                message: "目标服：\(store.selectedServerName)\n命令：\(script.prefix(180))",
                                confirmLabel: "立即执行"
                            ) {
                                Task { await store.runExec(workspace: workspaceRoot, script: script) }
                            }
                        }
                    }
                }
            }
            Spacer()
        }
        .padding(Theme.Metric.windowPad)
    }

    // MARK: - Parameter Prompt Sheet

    private func parameterPromptSheet(for btn: PspButtonSpec) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("输入命令参数 · \(btn.text)")
                .font(.system(size: 13.5, weight: .semibold))
            Text("命令标识：\(btn.command)（将填入模板中的 {cmd_para}）")
                .font(Theme.TypeStyle.caption)
                .foregroundStyle(.secondary)
            TextField("请输入参数（如技能ID / NPC ID / 关键词）", text: $cmdParaInput)
                .textFieldStyle(.roundedBorder)
                .font(Theme.mono)
                .onSubmit {
                    submitParaButton(btn)
                }
            HStack {
                Spacer()
                Button("取消") { pendingParaButton = nil }
                Button("执行") { submitParaButton(btn) }
                    .buttonStyle(HIGProminentButtonStyle())
                    .disabled(cmdParaInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 420)
    }

    private func submitParaButton(_ btn: PspButtonSpec) {
        let p = cmdParaInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        pendingParaButton = nil
        Task {
            await store.runCommand(workspace: workspaceRoot, name: btn.command, para: p, title: "\(btn.text) (\(p))")
        }
    }

    private static func formattedNow() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: Date())
    }
}

// MARK: - Bottom Streaming Log Drawer

private struct PspLogPane: View {
    @ObservedObject var store: PspStore
    @State private var filterText: String = ""

    private var visibleLogs: [PspLogEntry] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return store.logs }
        return store.logs.filter { $0.message.lowercased().contains(q) || $0.level.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                if store.isRunning {
                    ProgressView().controlSize(.mini)
                    Text("执行中：\(store.currentTaskTitle)")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                } else {
                    Text("PSP 执行日志（\(store.logs.count) 行，拖拽分隔线可拉伸）")
                        .font(.system(size: 11, weight: .semibold))
                }
                if let ok = store.lastSuccess, let msg = store.lastMessage {
                    Text(msg)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(ok ? Color.green : Color.red)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
                TextField("过滤日志…", text: $filterText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5))
                    .frame(width: 140)
                if store.isRunning {
                    Button("中止等待") { store.cancelActiveTask() }
                        .controlSize(.mini)
                }
                Button("复制全部") {
                    let all = visibleLogs.map { "[\($0.ts)] [\($0.level)] \($0.message)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(all, forType: .string)
                }
                .controlSize(.mini)
                .disabled(visibleLogs.isEmpty)
                Button("清空") { store.clearLogs() }
                    .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.headerBackground)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if visibleLogs.isEmpty {
                            Text("（暂无执行日志 · 请先选择服务器并点击「连接并锁服」）")
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                                .padding(8)
                        } else {
                            ForEach(visibleLogs) { entry in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("[\(entry.ts)]")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.tertiary)
                                    if entry.isAgent {
                                        Text("Agent")
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Color.indigo)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.indigo.opacity(0.14)))
                                    }
                                    Text(entry.message)
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(entry.color)
                                        .textSelection(.enabled)
                                }
                                .id(entry.id)
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Theme.wellBackground)
                .onChange(of: store.logs.count) { _, _ in
                    if let last = visibleLogs.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }
}
