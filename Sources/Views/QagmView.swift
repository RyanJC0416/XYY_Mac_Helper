import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - Window Pin Bridge (for standalone floating window)

private struct QagmFloatWindowAccessor: NSViewRepresentable {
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

// MARK: - Module Navigation

enum QagmModuleTab: String, CaseIterable, Identifiable, Hashable {
    case gm = "GM 指令"
    case catalog = "GM 目录"
    case combat = "战斗调试"
    case npc = "NPC 调试"
    case mission = "任务调试"
    case teleport = "传送与位置"
    case monitor = "物件与监控"
    case env = "账号与环境"
    var id: String { rawValue }
}

// MARK: - Main QAGM Workbench View

struct QagmView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openWindow) private var openWindow
    let isFloatingWindow: Bool

    @State private var activeTab: QagmModuleTab = .gm
    @State private var showConnPopover: Bool = false

    init(isFloatingWindow: Bool = false) {
        self.isFloatingWindow = isFloatingWindow
    }

    var body: some View {
        QagmContentView(
            store: state.qagmStore,
            workspaceRoot: state.resolvedWorkspaceRoot(),
            isFloatingWindow: isFloatingWindow,
            activeTab: $activeTab,
            showConnPopover: $showConnPopover,
            onOpenFloat: { openWindow(id: "qagm-float") }
        )
    }
}

private struct QagmContentView: View {
    @ObservedObject var store: QagmStore
    let workspaceRoot: String
    let isFloatingWindow: Bool
    @Binding var activeTab: QagmModuleTab
    @Binding var showConnPopover: Bool
    let onOpenFloat: () -> Void
    @State private var visitedTabs: Set<QagmModuleTab> = [.gm]
    @State private var hasStartedSession: Bool = false
    @State private var focusCatalogSearchToken: Int = 0

    private var connectionSubtitle: String {
        guard let st = store.status, st.running else {
            return "未检测到 Unity 桥接（默认自动扫描 127.0.0.1:8790–8799）"
        }
        let clientTag = st.isEditor ? "Editor" : "Player"
        let roleInfo = st.isLoggedIn ? "\(st.roleName) · rid:\(st.roleRid) · map:\(st.mapId)" : "未登录角色"
        let net = st.isConnected ? "在线" : "离线"
        return "\(clientTag) :\(st.port) · \(net) · \(roleInfo)"
    }

    var body: some View {
        VStack(spacing: 0) {
            HIGPageHeader(
                title: "QA 御令台",
                subtitle: connectionSubtitle,
                icon: "wand.and.stars",
                iconColor: .indigo
            ) {
                HStack(spacing: 8) {
                    Button {
                        Task { await store.probeBridge(autoDiscover: true, silent: false) }
                    } label: {
                        HStack(spacing: 5) {
                            StatusDot(on: store.isConnected, size: 6)
                            Text(store.isProbing ? "探查中…" : (store.isConnected ? "已连接" : "探查灵脉"))
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .help("自动扫描 bridge.json 与 8790–8799 端口")

                    Button {
                        showConnPopover.toggle()
                    } label: {
                        Label("连接与云端", systemImage: "slider.horizontal.3")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .popover(isPresented: $showConnPopover, arrowEdge: .bottom) {
                        connectionSettingsPopover
                    }

                    if isFloatingWindow {
                        Button {
                            store.settings.alwaysOnTop.toggle()
                            store.saveSettings()
                        } label: {
                            Image(systemName: store.settings.alwaysOnTop ? "pin.fill" : "pin")
                                .font(.system(size: 11))
                        }
                        .controlSize(.small)
                        .help(store.settings.alwaysOnTop ? "取消置顶" : "窗口置顶")
                    } else {
                        Button {
                            onOpenFloat()
                        } label: {
                            Label("独立窗", systemImage: "macwindow.on.rectangle")
                                .font(.system(size: 11))
                        }
                        .controlSize(.small)
                        .fixedSize()
                        .help("打开独立 QA 御令台窗口（支持置顶）")
                    }

                    Button {
                        store.settings.showLogDrawer.toggle()
                        store.saveSettings()
                    } label: {
                        Image(systemName: store.settings.showLogDrawer ? "terminal.fill" : "terminal")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .help(store.settings.showLogDrawer ? "收起指令日志" : "展开指令日志")
                }
            }

            // Module switcher bar
            HStack(spacing: 10) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HIGSegmentBar(
                        items: QagmModuleTab.allCases,
                        selection: $activeTab,
                        title: { $0.rawValue }
                    )
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            .background(Theme.headerBackground.opacity(0.6))

            Divider()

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
                activeWorkspace
                    .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)

                if store.settings.showLogDrawer {
                    QagmLogPane(store: store)
                        .frame(minHeight: 110, idealHeight: 165, maxHeight: 320)
                }
            }
        }
        .background(Theme.canvasBackground)
        .background(
            ZStack {
                if isFloatingWindow {
                    QagmFloatWindowAccessor(alwaysOnTop: store.settings.alwaysOnTop)
                }
                // macOS 快捷键（避免与侧栏 ⌘1-⌘7 冲突）：⌘K 搜索目录、⌘L 折叠日志、⌃1 战斗调试、⌃2 任务调试
                Group {
                    Button("") {
                        activeTab = .catalog
                        visitedTabs.insert(.catalog)
                        focusCatalogSearchToken &+= 1
                    }
                    .keyboardShortcut("k", modifiers: .command)

                    Button("") {
                        store.settings.showLogDrawer.toggle()
                        store.saveSettings()
                    }
                    .keyboardShortcut("l", modifiers: .command)

                    Button("") {
                        activeTab = .combat
                        visitedTabs.insert(.combat)
                    }
                    .keyboardShortcut("1", modifiers: .control)

                    Button("") {
                        activeTab = .mission
                        visitedTabs.insert(.mission)
                    }
                    .keyboardShortcut("2", modifiers: .control)
                }
                .opacity(0.001)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
            }
        )
        .onAppear {
            visitedTabs.insert(activeTab)
            if !hasStartedSession {
                hasStartedSession = true
                store.seedWorkspaceContextIfNeeded(workspaceRoot: workspaceRoot)
                store.startHeartbeat()
            }
        }
        .onChange(of: activeTab) { _, newTab in
            visitedTabs.insert(newTab)
        }
        .onDisappear {
            if isFloatingWindow {
                store.stopAllPolling()
            }
        }
    }

    private var activeWorkspace: some View {
        ZStack {
            ForEach(QagmModuleTab.allCases) { tab in
                if visitedTabs.contains(tab) || activeTab == tab {
                    let isActive = (activeTab == tab)
                    qagmTabView(for: tab)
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
    private func qagmTabView(for tab: QagmModuleTab) -> some View {
        switch tab {
        case .gm: QagmGmWorkspace(store: store)
        case .catalog: QagmCatalogWorkspace(store: store, catalog: store.catalogStore, workspaceRoot: workspaceRoot, focusSearchToken: $focusCatalogSearchToken)
        case .combat: QagmCombatWorkspace(store: store, catalog: store.catalogStore, workspaceRoot: workspaceRoot)
        case .npc: QagmNpcWorkspace(store: store)
        case .mission: QagmMissionWorkspace(store: store, autoRun: store.missionAutoRun, workspaceRoot: workspaceRoot)
        case .teleport: QagmTeleportWorkspace(store: store)
        case .monitor: QagmMonitorWorkspace(store: store)
        case .env: QagmEnvWorkspace(store: store)
        }
    }

    private var connectionSettingsPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("QAGM 连接与云端配置")
                .font(.system(size: 13, weight: .semibold))

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Unity 桥接")
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("http://127.0.0.1:8790", text: $store.bridgeURL)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.mono)
                        Button("探测") {
                            Task { await store.probeBridge(autoDiscover: false, silent: false) }
                        }
                        .controlSize(.small)
                    }
                }
                GridRow {
                    Text("云端洞府")
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        TextField("http://<LAN-IP>:5000", text: $store.shareURL)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.mono)
                        Button("叩问洞府") {
                            Task { await store.testShareServer() }
                        }
                        .controlSize(.small)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Button("从工作区导入预设与坐标") {
                    store.importFromWorkspace(workspaceRoot: workspaceRoot)
                }
                .controlSize(.small)
                .disabled(workspaceRoot.isEmpty)

                Button("本地网络权限") {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                        NSWorkspace.shared.open(u)
                    }
                }
                .controlSize(.small)
                .help("若连局域网云端洞府报 offline，请在此授权 XYY_Mac_Helper 本地网络权限")

                Spacer()

                Button("保存") {
                    store.saveSettings()
                    showConnPopover = false
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 460)
    }
}

// MARK: - Bottom Log Drawer

private struct QagmLogPane: View {
    @ObservedObject var store: QagmStore

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Text("指令回执与执行日志（\(store.logs.count)）")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if let logURL = store.disk.currentSessionLogURL() {
                    Button("Finder 显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([logURL])
                    }
                    .controlSize(.mini)
                }
                Button("复制全部") {
                    let txt = store.logs.map { "[\($0.time)] [\($0.kind)] [\($0.ok ? "OK" : "FAIL")] \($0.command) // \($0.message)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(txt, forType: .string)
                }
                .controlSize(.mini)
                .disabled(store.logs.isEmpty)
                Button("清空") {
                    store.clearLogs()
                }
                .controlSize(.mini)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if store.logs.isEmpty {
                            Text("（等待发送 GM 或调试请求… 注意：服务器 GM 为单向异步派发，回执“已发送”代表指令已入队）")
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(store.logs) { entry in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text("[\(entry.time)]")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.tertiary)
                                    Text("[\(entry.kind)]")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(entry.kind == "client" ? Color.blue : Color.purple)
                                    Text(entry.ok ? "OK" : "FAIL")
                                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(entry.ok ? Color.green : Color.red)
                                    Text("\(entry.command) // \(entry.message)")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(entry.ok ? Color.primary : Color.red)
                                        .textSelection(.enabled)
                                }
                                .id(entry.id)
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: store.logs.count) { _, _ in
                    if let last = store.logs.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius).fill(Theme.wellBackground))
            .overlay(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius).strokeBorder(Theme.border, lineWidth: 1))
        }
        .padding(.horizontal, Theme.Metric.windowPad)
        .padding(.vertical, 8)
        .background(Theme.cardBackground)
    }
}

// MARK: - 1. GM 指令工作区（单行 + 混合复合 + 预设树）

private struct QagmGmWorkspace: View {
    @ObservedObject var store: QagmStore
    @State private var simpleKind: String = "server"
    @State private var simpleInput: String = ""

    @State private var presetSearch: String = ""
    @State private var expandedGroups: Set<String> = []
    @State private var draftGroup: String = "常用"
    @State private var draftName: String = ""
    @State private var draftCommand: String = ""
    @State private var batchBusy: Bool = false

    private var filteredPresets: [QagmComplexPreset] {
        let q = presetSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.complexPresets }
        return store.complexPresets.filter {
            $0.group.lowercased().contains(q)
                || $0.name.lowercased().contains(q)
                || $0.command.lowercased().contains(q)
        }
    }

    private var groupedPresets: [(group: String, items: [QagmComplexPreset])] {
        let dict = Dictionary(grouping: filteredPresets) { $0.group.isEmpty ? "默认分组" : $0.group }
        return dict.keys.sorted().map { ($0, dict[$0] ?? []) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Simple GM Top Bar
            HStack(spacing: 8) {
                Picker("", selection: $simpleKind) {
                    Text("服务器 GM").tag("server")
                    Text("客户端 GM").tag("client")
                }
                .labelsHidden()
                .frame(width: 112)
                .controlSize(.small)

                TextField("输入单条 GM 指令，回车发送（例如：add_item 4010022 10 / clear_cd）", text: $simpleInput)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.mono)
                    .onSubmit {
                        let cmd = simpleInput
                        Task {
                            if await store.sendSingleGm(kind: simpleKind, command: cmd) {
                                simpleInput = ""
                            }
                        }
                    }

                Button {
                    let cmd = simpleInput
                    Task {
                        if await store.sendSingleGm(kind: simpleKind, command: cmd) {
                            simpleInput = ""
                        }
                    }
                } label: {
                    Label("发送", systemImage: "paperplane.fill")
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 10)
            .background(Theme.cardBackground.opacity(0.6))

            Divider()

            HSplitView {
                // Left: Presets Tree
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        HIGSearchField(prompt: "搜索复合预设…（\(store.complexPresets.count)）", text: $presetSearch)
                        MiniButton(icon: "icloud.and.arrow.down", help: "从云端刷新复合预设") {
                            Task { await store.refreshComplexPresetsFromCloud() }
                        }
                        MiniButton(icon: "doc.badge.plus", help: "导入 .txt 复合预设文件") {
                            importTxtPresets()
                        }
                    }
                    .padding(10)

                    Divider()

                    if groupedPresets.isEmpty {
                        HIGEmptyState(
                            icon: "text.badge.plus",
                            title: "暂无复合指令预设",
                            caption: "可在右侧编辑复合命令保存，或从右上角「连接与云端」导入工作区预设 / 拉取云端洞府。"
                        )
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(groupedPresets, id: \.group) { grp in
                                    let isOpen = !presetSearch.isEmpty || expandedGroups.contains(grp.group)
                                    VStack(spacing: 0) {
                                        Button {
                                            if expandedGroups.contains(grp.group) { expandedGroups.remove(grp.group) }
                                            else { expandedGroups.insert(grp.group) }
                                        } label: {
                                            HStack(spacing: 6) {
                                                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(.secondary)
                                                Text(grp.group)
                                                    .font(.system(size: 12, weight: .semibold))
                                                Spacer()
                                                Pill(text: "\(grp.items.count)")
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 5)
                                            .higHoverRow(cornerRadius: 5)
                                        }
                                        .buttonStyle(.plain)

                                        if isOpen {
                                            ForEach(grp.items) { p in
                                                HStack(spacing: 6) {
                                                    Text(p.name)
                                                        .font(.system(size: 11.5))
                                                        .lineLimit(1)
                                                    Spacer()
                                                    Button("执行") {
                                                        Task { _ = await store.sendMixedBatch(p.command) }
                                                    }
                                                    .controlSize(.mini)
                                                }
                                                .padding(.leading, 22)
                                                .padding(.trailing, 8)
                                                .padding(.vertical, 4)
                                                .higHoverRow(cornerRadius: 5)
                                                .onTapGesture {
                                                    draftGroup = p.group
                                                    draftName = p.name
                                                    draftCommand = p.command
                                                }
                                                .contextMenu {
                                                    Button("载入到右侧编辑") {
                                                        draftGroup = p.group
                                                        draftName = p.name
                                                        draftCommand = p.command
                                                    }
                                                    Button("立即顺序执行") {
                                                        Task { _ = await store.sendMixedBatch(p.command) }
                                                    }
                                                    Divider()
                                                    Button("删除预设", role: .destructive) {
                                                        Task { await store.deleteComplexPreset(p) }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    .background(RoundedRectangle(cornerRadius: 7).fill(Theme.cardBackground))
                                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.border, lineWidth: 1))
                                }
                            }
                            .padding(10)
                        }
                    }
                }
                .frame(minWidth: 260, idealWidth: 320, maxWidth: 420)

                // Right: Complex Editor
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("分组")
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                        TextField("分组名", text: $draftGroup)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 130)
                        Text("名称")
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                        TextField("预设名称", text: $draftName)
                            .textFieldStyle(.roundedBorder)
                        Spacer()
                    }

                    Text("支持多行混排前缀：client: / [client] / 客户端: / server: / [server] / 服务器:（无前缀默认 server）")
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)

                    TextEditor(text: $draftCommand)
                        .font(Theme.mono)
                        .padding(6)
                        .background(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius).fill(Theme.wellBackground))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius).strokeBorder(Theme.borderStrong, lineWidth: 1))

                    HStack(spacing: 8) {
                        Button("推送云端") {
                            let g = draftGroup.trimmingCharacters(in: .whitespacesAndNewlines)
                            let n = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let c = draftCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !n.isEmpty, !c.isEmpty else {
                                store.showNotice("保存前请填写预设名称和指令内容", isError: true)
                                return
                            }
                            Task {
                                await store.saveAndPushComplexPreset(
                                    QagmComplexPreset(group: g.isEmpty ? "默认分组" : g, name: n, command: c),
                                    toCloud: true
                                )
                            }
                        }
                        .controlSize(.regular)

                        Button("仅存本地") {
                            let g = draftGroup.trimmingCharacters(in: .whitespacesAndNewlines)
                            let n = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let c = draftCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !n.isEmpty, !c.isEmpty else {
                                store.showNotice("保存前请填写预设名称和指令内容", isError: true)
                                return
                            }
                            Task {
                                await store.saveAndPushComplexPreset(
                                    QagmComplexPreset(group: g.isEmpty ? "默认分组" : g, name: n, command: c),
                                    toCloud: false
                                )
                            }
                        }
                        .controlSize(.regular)

                        Spacer()

                        Button {
                            guard !batchBusy else { return }
                            batchBusy = true
                            Task {
                                _ = await store.sendMixedBatch(draftCommand)
                                batchBusy = false
                            }
                        } label: {
                            Label(batchBusy ? "执行中…" : "顺序执行", systemImage: "play.fill")
                        }
                        .buttonStyle(HIGProminentButtonStyle())
                        .controlSize(.regular)
                    }
                }
                .padding(14)
            }
        }
    }

    private func importTxtPresets() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url,
           let raw = try? String(contentsOf: url, encoding: .utf8) {
            let fallbackName = url.deletingPathExtension().lastPathComponent
            let parsed = QagmCommandParser.parseTxtPresets(raw, fallbackGroup: "导入", fallbackName: fallbackName)
            guard !parsed.isEmpty else {
                store.showNotice("文件内未解析出有效指令", isError: true)
                return
            }
            Task {
                for p in parsed {
                    await store.saveAndPushComplexPreset(p, toCloud: false)
                }
                store.showNotice("已导入 \(parsed.count) 条复合预设", isError: false)
            }
        }
    }
}

// MARK: - 2. 战斗调试工作区（回读强校验 + set_battle_attr + /battle/state 实时诊断）

private struct QagmCombatWorkspace: View {
    @ObservedObject var store: QagmStore
    @ObservedObject var catalog: QagmCatalogStore
    let workspaceRoot: String
    @State private var speedInput: String = ""
    @State private var damageInput: String = ""
    @State private var battleRidInput: String = ""

    // 战斗属性设置 (set_battle_attr, CL 252198)
    @State private var attrSearchText: String = ""
    @State private var selectedAttrId: Int? = nil
    @State private var attrValueInput: String = ""
    @State private var confirmBattleAttr: Bool = false

    private let speedPresets: [Double] = [0.5, 1.0, 1.5, 2.0, 3.0, 5.0]
    private let damagePresets: [Double] = [0.0, 0.5, 1.0, 2.0, 5.0, 10.0]

    private var filteredBattleAttrs: [QagmBattleAttribute] {
        let q = QagmSearch(attrSearchText, minimumLength: 2)
        return q.rank(catalog.battleAttributes) { attr in
            if q.isExact("\(attr.id)") || q.isExact(attr.label) { return Int.max }
            return q.score(fields: [attr.label, "\(attr.id)"])
        }
    }

    private var selectedBattleAttr: QagmBattleAttribute? {
        catalog.battleAttributes.first { $0.id == selectedAttrId }
    }

    private var parsedBattleAttrInt32: Int32? {
        Int32(attrValueInput.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private var battleAttrPreviewCommand: String? {
        guard let attr = selectedBattleAttr, let val = parsedBattleAttrInt32 else { return nil }
        return "set_battle_attr \(attr.id) \(val)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Metric.gap) {
                HStack(spacing: 8) {
                    StatusDot(on: store.combatStateLoaded && !store.combatStatusIsWarning, size: 6)
                    Text(store.combatStatusHint)
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(store.combatStatusIsWarning ? Color.orange : Color.secondary)
                        .lineLimit(1)
                    Spacer()
                    if let synced = store.combatSyncedAt {
                        Text("同步于 \(Self.fmt.string(from: synced))")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.tertiary)
                    }
                    Button("从 Unity 同步状态") {
                        Task {
                            await store.syncCombatState()
                            if store.combatState.isKnown("speedRatio") {
                                speedInput = String(format: "%.2g", store.combatState.speedRatio)
                            }
                            if store.combatState.isKnown("damageRatio") {
                                damageInput = String(format: "%.2g", store.combatState.damageRatio)
                            }
                        }
                    }
                    .controlSize(.small)
                }

                // Speed & Damage Ratios
                HStack(alignment: .top, spacing: Theme.Metric.gap) {
                    Card(
                        title: "移动速度调整",
                        icon: "figure.run",
                        subtitle: store.combatState.isKnown("speedRatio")
                            ? "当前 \(String(format: "%.2g×", store.combatState.speedRatio))"
                            : "未读取"
                    ) {
                        HStack(spacing: 6) {
                            TextField("0~10", text: $speedInput)
                                .textFieldStyle(.roundedBorder)
                                .font(Theme.mono)
                                .frame(width: 72)
                            Button("应用") { applySpeed(speedInput) }
                                .buttonStyle(HIGProminentButtonStyle())
                                .controlSize(.small)
                            Button("重置 1.0x") {
                                speedInput = "1.0"
                                applySpeed("1.0")
                            }
                            .controlSize(.small)
                            Spacer()
                        }
                        HStack(spacing: 4) {
                            ForEach(speedPresets, id: \.self) { v in
                                let active = store.combatState.isKnown("speedRatio") && abs(store.combatState.speedRatio - v) < 0.01
                                Button("\(String(format: "%.1gx", v))") {
                                    speedInput = String(format: "%.2g", v)
                                    applySpeed(speedInput)
                                }
                                .buttonStyle(HIGPushButtonStyle())
                                .tint(active ? .accentColor : .secondary)
                                .controlSize(.mini)
                            }
                        }
                    }

                    Card(
                        title: "玩家伤害倍数",
                        icon: "bolt.fill",
                        subtitle: store.combatState.isKnown("damageRatio")
                            ? "当前 \(String(format: "%.2g×", store.combatState.damageRatio))"
                            : "未读取"
                    ) {
                        HStack(spacing: 6) {
                            TextField("0~100", text: $damageInput)
                                .textFieldStyle(.roundedBorder)
                                .font(Theme.mono)
                                .frame(width: 72)
                            Button("应用") { applyDamage(damageInput) }
                                .buttonStyle(HIGProminentButtonStyle())
                                .controlSize(.small)
                            Button("重置 1.0x") {
                                damageInput = "1.0"
                                applyDamage("1.0")
                            }
                            .controlSize(.small)
                            Spacer()
                        }
                        HStack(spacing: 4) {
                            ForEach(damagePresets, id: \.self) { v in
                                let active = store.combatState.isKnown("damageRatio") && abs(store.combatState.damageRatio - v) < 0.01
                                Button("\(String(format: "%.1gx", v))") {
                                    damageInput = String(format: "%.2g", v)
                                    applyDamage(damageInput)
                                }
                                .buttonStyle(HIGPushButtonStyle())
                                .tint(active ? .accentColor : .secondary)
                                .controlSize(.mini)
                            }
                        }
                    }
                }

                // Toggles Grid
                HStack(alignment: .top, spacing: Theme.Metric.gap) {
                    Card(title: "战斗核心开关", icon: "shield.fill") {
                        combatToggleRow("主角无敌", subtitle: "set_player_invincible", fieldKey: "playerInvincible", value: store.combatState.playerInvincible) { on in
                            await sendToggle("playerInvincible", "set_player_invincible", on)
                        }
                        Divider()
                        combatToggleRow("伤害跳字", subtitle: "set_damage_numbers", fieldKey: "damageNumbers", value: store.combatState.damageNumbers) { on in
                            await sendToggle("damageNumbers", "set_damage_numbers", on)
                        }
                        Divider()
                        combatToggleRow("NPC AI 开关", subtitle: "跨登录/切图保持生效", fieldKey: "clientAi", value: store.combatState.clientAi) { on in
                            await sendToggle("clientAi", "set_client_ai", on)
                        }
                        Divider()
                        combatToggleRow("运行时碰撞框 (Editor)", subtitle: "set_runtime_collision_wire", fieldKey: "runtimeCollisionWire", value: store.combatState.runtimeCollisionWire) { on in
                            await sendToggle("runtimeCollisionWire", "set_runtime_collision_wire", on)
                        }
                        Divider()
                        HIGSettingRow(icon: "clock.arrow.circlepath", iconColor: store.noCooldownOn ? .orange : .secondary,
                                      title: "无 CD 模式（本地态）", subtitle: "开启时发送 cd 0 + clear_cd") {
                            HStack(spacing: 6) {
                                Button("仅清除当前 CD") {
                                    Task { _ = await store.sendSingleGm(kind: "server", command: "clear_cd") }
                                }
                                .controlSize(.small)
                                Toggle("", isOn: Binding(
                                    get: { store.noCooldownOn },
                                    set: { on in
                                        store.noCooldownOn = on
                                        Task {
                                            if on {
                                                _ = await store.sendSingleGm(kind: "server", command: "cd 0", silentSuccess: true)
                                                _ = await store.sendSingleGm(kind: "server", command: "clear_cd")
                                            } else {
                                                _ = await store.sendSingleGm(kind: "server", command: "cd 1")
                                            }
                                        }
                                    }
                                ))
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .controlSize(.small)
                            }
                        }
                    }

                    Card(title: "无限资源 & 受击免疫", icon: "infinity") {
                        combatToggleRow("无限 HP", subtitle: "set_infinite_hp", fieldKey: "infiniteHp", value: store.combatState.infiniteHp) { on in
                            await sendToggle("infiniteHp", "set_infinite_hp", on)
                        }
                        Divider()
                        combatToggleRow("无限神识 (MP)", subtitle: "set_infinite_mp", fieldKey: "infiniteMp", value: store.combatState.infiniteMp) { on in
                            await sendToggle("infiniteMp", "set_infinite_mp", on)
                        }
                        Divider()
                        combatToggleRow("无限灵力 (SP)", subtitle: "set_infinite_sp", fieldKey: "infiniteSp", value: store.combatState.infiniteSp) { on in
                            await sendToggle("infiniteSp", "set_infinite_sp", on)
                        }
                        Divider()
                        combatToggleRow("无限精血", subtitle: "set_infinite_essence_blood", fieldKey: "infiniteEssenceBlood", value: store.combatState.infiniteEssenceBlood) { on in
                            await sendToggle("infiniteEssenceBlood", "set_infinite_essence_blood", on)
                        }
                        Divider()
                        combatToggleRow("受击动作免疫", subtitle: "set_hit_action_immune", fieldKey: "hitActionImmune", value: store.combatState.hitActionImmune) { on in
                            await sendToggle("hitActionImmune", "set_hit_action_immune", on)
                        }
                        Divider()
                        combatToggleRow("受击位移免疫", subtitle: "set_hit_move_immune", fieldKey: "hitMoveImmune", value: store.combatState.hitMoveImmune) { on in
                            await sendToggle("hitMoveImmune", "set_hit_move_immune", on)
                        }
                    }
                }

                // 战斗属性设置 (set_battle_attr, CL 252198)
                battleAttributeCard

                // Live Battle State Diagnostic (/battle/state)
                Card(title: "实时战斗 / 行为树诊断 (/battle/state)", icon: "waveform.path.ecg") {
                    HStack(spacing: 6) {
                        TextField("可选 target RID（留空查当前单位）", text: $battleRidInput)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.monoSmall)
                            .frame(width: 200)
                        Button("查询实时状态") {
                            Task { await store.refreshBattleState(rid: battleRidInput) }
                        }
                        .controlSize(.small)
                    }
                } content: {
                    if store.battleStates.isEmpty {
                        Text("点击右上角「查询实时状态」读取运行中的行为树节点（BT）、TimeAction 与投射物/发射器。")
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.battleStates) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    Text("RID \(item.rid)")
                                        .font(Theme.mono)
                                    Pill(text: item.isFighting ? "战斗中" : "脱战", color: item.isFighting ? .orange : .secondary)
                                    if item.btRunning {
                                        Pill(text: "BT: \(item.btName) → \(item.btNode)", color: .blue)
                                    }
                                    if item.hasLockedTarget {
                                        Pill(text: "锁定 \(item.lockedTargetRid)", color: .purple)
                                    }
                                    Spacer()
                                }
                                if !item.timeActions.isEmpty {
                                    Text("TimeActions: \(item.timeActions.joined(separator: ", "))")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.secondary)
                                }
                                if !item.emitters.isEmpty || !item.projectiles.isEmpty {
                                    Text("Emitters: \(item.emitters.count) · Projectiles: \(item.projectiles.count)")
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wellBackground))
                        }
                    }
                }
            }
            .padding(Theme.Metric.windowPad)
        }
        .onAppear {
            catalog.configureWorkspace(workspaceRoot)
            Task {
                await store.syncCombatState()
                if store.combatState.isKnown("speedRatio") {
                    speedInput = String(format: "%.2g", store.combatState.speedRatio)
                }
                if store.combatState.isKnown("damageRatio") {
                    damageInput = String(format: "%.2g", store.combatState.damageRatio)
                }
            }
        }
        .onChange(of: store.bridgeURL) { _, _ in
            attrValueInput = ""
        }
        .alert("确认修改角色战斗属性？", isPresented: $confirmBattleAttr) {
            Button("确认写入", role: .destructive) {
                guard let attr = selectedBattleAttr,
                      let val = parsedBattleAttrInt32,
                      let roleRid = store.status?.roleRid, !roleRid.isEmpty else { return }
                Task { _ = await store.sendBattleAttrGuarded(attr: attr, value: val, expectedRoleRid: roleRid) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            let roleName = store.status?.roleName ?? "未知角色"
            let roleRid = store.status?.roleRid ?? ""
            Text(
                "将修改 \(store.bridgeURL) 的角色「\(roleName)」（RID \(roleRid)）战斗属性：\n\n"
                + "\(selectedBattleAttr?.display ?? "")  →  \(attrValueInput.trimmingCharacters(in: .whitespaces))\n\n"
                + "\(battleAttrPreviewCommand ?? "")\n（提交前将再次复核 /status 防止切号误写）"
            )
        }
    }

    private var battleAttributeCard: some View {
        Card(
            title: "战斗属性设置（set_battle_attr）",
            icon: "dial.high.fill",
            subtitle: "来自 qagm_commands.json · 共 \(catalog.battleAttributes.count) 项"
        ) {
            HStack(spacing: 6) {
                Button("重载目录") { catalog.reload() }
                    .controlSize(.small)
                Button("另选 JSON…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = false
                    panel.allowedContentTypes = [.json]
                    if panel.runModal() == .OK, let url = panel.url {
                        catalog.reload(customPath: url.path)
                    }
                }
                .controlSize(.small)
            }
        } content: {
            if catalog.battleAttributes.isEmpty {
                Notice(icon: "exclamationmark.triangle.fill", color: .orange,
                       text: catalog.loadError ?? "未读取到 set_battle_attr 属性列表，请点击右上角「另选 JSON…」加载 qagm_commands.json。")
            } else {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            TextField("按属性名或 ID 搜索…", text: $attrSearchText)
                                .textFieldStyle(.roundedBorder)
                                .controlSize(.small)
                            if !attrSearchText.isEmpty {
                                Button("清空") { attrSearchText = "" }.controlSize(.mini)
                            }
                        }
                        List(filteredBattleAttrs, selection: $selectedAttrId) { attr in
                            HStack(spacing: 8) {
                                Text("\(attr.id)")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 44, alignment: .leading)
                                Text(attr.label)
                                    .font(.system(size: 11.5))
                                    .lineLimit(1)
                            }
                            .tag(attr.id)
                        }
                        .listStyle(.inset)
                        .frame(height: 170)
                        .onChange(of: selectedAttrId) { _, _ in attrValueInput = "" }
                    }
                    .frame(minWidth: 230, maxWidth: 300)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(selectedBattleAttr?.display ?? "请在左侧选择要修改的战斗属性")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(selectedBattleAttr != nil ? Color.primary : Color.secondary)

                        Text("目标：当前登录角色（新数值请按服务器原始整数单位填写，支持 Int32）")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)

                        TextField("输入 32 位整数", text: $attrValueInput)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.mono)
                            .frame(width: 210)

                        Text(battleAttrPreviewCommand ?? "选定属性并输入有效 32 位整数后预览指令")
                            .font(Theme.monoSmall)
                            .foregroundStyle(battleAttrPreviewCommand != nil ? Color.primary : Color.secondary)
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.wellBackground))
                            .textSelection(.enabled)

                        HStack(spacing: 8) {
                            Button("确认修改…") {
                                guard let st = store.status, st.isConnected, st.isLoggedIn, !st.roleRid.isEmpty else {
                                    store.showNotice("未确认当前登录角色，请先连接并进入游戏", isError: true)
                                    Task { await store.refreshStatus(silent: false) }
                                    return
                                }
                                confirmBattleAttr = true
                            }
                            .buttonStyle(HIGProminentButtonStyle())
                            .controlSize(.small)
                            .disabled(battleAttrPreviewCommand == nil)

                            Button("复制指令") {
                                guard let cmd = battleAttrPreviewCommand else { return }
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(cmd, forType: .string)
                                store.showNotice("已复制：\(cmd)", isError: false)
                            }
                            .controlSize(.small)
                            .disabled(battleAttrPreviewCommand == nil)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func combatToggleRow(_ title: String, subtitle: String, fieldKey: String, value: Bool, onChange: @escaping (Bool) async -> Void) -> some View {
        let known = store.combatState.isKnown(fieldKey)
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(subtitle).font(Theme.monoSmall).foregroundStyle(.tertiary)
            }
            Spacer()
            Text(known ? (value ? "已开" : "已关") : "未知")
                .font(Theme.monoSmall)
                .foregroundStyle(known ? (value ? Color.green : Color.secondary) : Color.orange)
            Toggle("", isOn: Binding(
                get: { known ? value : false },
                set: { next in Task { await onChange(next) } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .labelsHidden()
            .tint(.green)
        }
        .padding(.vertical, 2)
    }

    private func sendToggle(_ fieldKey: String, _ cmdPrefix: String, _ on: Bool) async {
        _ = await store.sendCombatClientVerified(
            field: fieldKey,
            expected: on ? 1 : 0,
            command: "\(cmdPrefix) \(on ? 1 : 0)"
        )
    }

    private func applySpeed(_ raw: String) {
        guard let v = Double(raw.trimmingCharacters(in: .whitespaces)), v.isFinite, v >= 0, v <= 10 else {
            store.showNotice("速度倍数需在 0 ~ 10 之间", isError: true)
            return
        }
        Task {
            _ = await store.sendCombatClientVerified(field: "speedRatio", expected: v, command: "set_speed_ratio \(v)")
        }
    }

    private func applyDamage(_ raw: String) {
        guard let v = Double(raw.trimmingCharacters(in: .whitespaces)), v.isFinite, v >= 0, v <= 100 else {
            store.showNotice("伤害倍数需在 0 ~ 100 之间", isError: true)
            return
        }
        Task {
            _ = await store.sendCombatClientVerified(field: "damageRatio", expected: v, command: "set_damage_ratio \(v)")
        }
    }

    private static let fmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()
}

// MARK: - 5. 传送与位置工作区

private enum TeleportSubTab: String, CaseIterable, Identifiable, Hashable {
    case points = "传送点位"
    case maps = "传送地图"
    case initPos = "初始化位置"
    var id: String { rawValue }
}

private struct QagmTeleportWorkspace: View {
    @ObservedObject var store: QagmStore
    @State private var subTab: TeleportSubTab = .points

    // Points
    @State private var ptName = ""
    @State private var ptGroup = ""
    @State private var ptX = "0"
    @State private var ptY = "0"
    @State private var ptZ = "0"
    @State private var ptFilter = ""

    // Maps
    @State private var mapName = ""
    @State private var mapIdStr = ""
    @State private var mapFilter = ""

    // InitPos
    @State private var initMapId = ""
    @State private var initX = ""
    @State private var initY = ""
    @State private var initZ = ""
    @State private var confirmClearInit = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HIGSegmentBar(items: TeleportSubTab.allCases, selection: $subTab, title: { $0.rawValue })
                Spacer()
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            Divider()

            switch subTab {
            case .points: pointsPane
            case .maps: mapsPane
            case .initPos: initPosPane
            }
        }
        .alert("确认清除初始化位置？", isPresented: $confirmClearInit) {
            Button("清除", role: .destructive) { Task { await store.clearInitPos() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空 DebugOptionStore 保存的开机自动传送坐标。")
        }
    }

    private var pointsPane: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Card(title: "传送坐标", icon: "location.fill") {
                        HStack(spacing: 8) {
                            Text("当前地图 ID").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            Pill(text: "\(store.status?.mapId ?? 0)", color: .blue)
                            Spacer()
                            Button("填入当前位置") {
                                Task {
                                    await store.refreshInitPos()
                                    if let p = store.initPos, p.currentOk {
                                        ptX = String(format: "%.2f", p.currentX)
                                        ptY = String(format: "%.2f", p.currentY)
                                        ptZ = String(format: "%.2f", p.currentZ)
                                    }
                                }
                            }
                            .controlSize(.small)
                        }
                        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                            GridRow {
                                Text("点位名称").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                                TextField("点位名称", text: $ptName).textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("共享分组").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                                TextField("留空按地图归类", text: $ptGroup).textFieldStyle(.roundedBorder)
                            }
                            GridRow {
                                Text("坐标 X / Y / Z").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                                HStack(spacing: 6) {
                                    TextField("X", text: $ptX).textFieldStyle(.roundedBorder).font(Theme.mono)
                                    TextField("Y", text: $ptY).textFieldStyle(.roundedBorder).font(Theme.mono)
                                    TextField("Z", text: $ptZ).textFieldStyle(.roundedBorder).font(Theme.mono)
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            Button {
                                guard let x = Double(ptX), let y = Double(ptY), let z = Double(ptZ) else {
                                    store.showNotice("坐标格式无效", isError: true); return
                                }
                                Task { _ = await store.sendSingleGm(kind: "client", command: "teleport \(x) \(y) \(z)") }
                            } label: {
                                Label("传送到此坐标", systemImage: "arrow.up.right.circle.fill")
                            }
                            .buttonStyle(HIGProminentButtonStyle())

                            Button("推送云端") {
                                let name = ptName.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard !name.isEmpty,
                                      let x = Double(ptX), let y = Double(ptY), let z = Double(ptZ) else {
                                    store.showNotice("请填写点位名称与有效坐标", isError: true); return
                                }
                                let mapId = store.status?.mapId ?? 0
                                Task {
                                    await store.pushTeleportPoint(QagmTeleportPoint(
                                        name: name,
                                        group: ptGroup.trimmingCharacters(in: .whitespacesAndNewlines),
                                        mapId: mapId,
                                        x: x, y: y, z: z
                                    ))
                                }
                            }
                            Spacer()
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(Theme.Metric.windowPad)
            }
            .frame(minWidth: 320, idealWidth: 370)

            // Saved Points List
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    HIGSearchField(prompt: "搜索点位或分组…（\(store.teleportPoints.count)）", text: $ptFilter)
                    Button("从云端刷新") {
                        Task { await store.refreshTeleportPointsFromCloud() }
                    }
                    .controlSize(.small)
                }
                .padding(10)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 6) {
                        let low = ptFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let list = store.teleportPoints.filter {
                            low.isEmpty || $0.name.lowercased().contains(low) || $0.group.lowercased().contains(low) || "\($0.mapId)".contains(low)
                        }
                        ForEach(list) { pt in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(pt.name).font(.system(size: 12, weight: .medium))
                                        Pill(text: pt.group.isEmpty ? "地图 \(pt.mapId)" : pt.group, color: .secondary)
                                    }
                                    Text(String(format: "map:%d  (%.2f, %.2f, %.2f)", pt.mapId, pt.x, pt.y, pt.z))
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("传送") {
                                    Task { _ = await store.sendSingleGm(kind: "client", command: "teleport \(pt.x) \(pt.y) \(pt.z)") }
                                }
                                .controlSize(.small)
                            }
                            .padding(8)
                            .higHoverCard(cornerRadius: 7)
                            .onTapGesture {
                                ptName = pt.name; ptGroup = pt.group
                                ptX = String(format: "%.2f", pt.x)
                                ptY = String(format: "%.2f", pt.y)
                                ptZ = String(format: "%.2f", pt.z)
                            }
                            .contextMenu {
                                Button("载入到表单") {
                                    ptName = pt.name; ptGroup = pt.group
                                    ptX = String(pt.x); ptY = String(pt.y); ptZ = String(pt.z)
                                }
                                Button("复制坐标") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("\(pt.x) \(pt.y) \(pt.z)", forType: .string)
                                }
                                Divider()
                                Button("删除点位", role: .destructive) {
                                    Task { await store.deleteTeleportPoint(pt) }
                                }
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private var mapsPane: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 10) {
                Card(title: "切换地图", icon: "map.fill") {
                    Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                        GridRow {
                            Text("地图名称").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            TextField("用于保存书签", text: $mapName).textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Map ID").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            TextField("例如 1001", text: $mapIdStr).textFieldStyle(.roundedBorder).font(Theme.mono)
                        }
                    }
                    HStack(spacing: 8) {
                        Button("切换地图") {
                            guard let mid = Int(mapIdStr.trimmingCharacters(in: .whitespaces)) else {
                                store.showNotice("Map ID 需为整数", isError: true); return
                            }
                            Task { _ = await store.sendSingleGm(kind: "server", command: "tp_to_inst \(mid) 0") }
                        }
                        .buttonStyle(HIGProminentButtonStyle())

                        Button("推送云端") {
                            let n = mapName.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !n.isEmpty, let mid = Int(mapIdStr.trimmingCharacters(in: .whitespaces)) else {
                                store.showNotice("请填写地图名称和整数 Map ID", isError: true); return
                            }
                            Task { await store.pushTeleportMap(QagmTeleportMap(name: n, mapId: mid)) }
                        }
                        Spacer()
                    }
                    .padding(.top, 4)
                }
                Spacer()
            }
            .padding(Theme.Metric.windowPad)
            .frame(minWidth: 290, idealWidth: 340)

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    HIGSearchField(prompt: "搜索地图名 / ID…（\(store.teleportMaps.count)）", text: $mapFilter)
                    Button("从云端刷新") {
                        Task { await store.refreshTeleportMapsFromCloud() }
                    }
                    .controlSize(.small)
                }
                .padding(10)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 6) {
                        let low = mapFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let list = store.teleportMaps.filter {
                            low.isEmpty || $0.name.lowercased().contains(low) || "\($0.mapId)".contains(low)
                        }
                        ForEach(list) { m in
                            HStack(spacing: 8) {
                                Text(m.name).font(.system(size: 12, weight: .medium))
                                Pill(text: "ID \(m.mapId)", color: .secondary)
                                Spacer()
                                Button("切图") {
                                    Task { _ = await store.sendSingleGm(kind: "server", command: "tp_to_inst \(m.mapId) 0") }
                                }
                                .controlSize(.small)
                            }
                            .padding(8)
                            .higHoverCard(cornerRadius: 7)
                            .onTapGesture { mapName = m.name; mapIdStr = String(m.mapId) }
                            .contextMenu {
                                Button("删除地图", role: .destructive) {
                                    Task { await store.deleteTeleportMap(m) }
                                }
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private var initPosPane: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Metric.gap) {
                HStack(spacing: 8) {
                    Button("刷新当前与已保存坐标") {
                        Task {
                            await store.refreshInitPos()
                            if let p = store.initPos {
                                initMapId = "\(p.currentOk ? p.currentMapId : p.mapId)"
                                initX = String(format: "%.2f", p.currentOk ? p.currentX : p.x)
                                initY = String(format: "%.2f", p.currentOk ? p.currentY : p.y)
                                initZ = String(format: "%.2f", p.currentOk ? p.currentZ : p.z)
                            }
                        }
                    }
                    .controlSize(.small)
                    Spacer()
                }

                if let p = store.initPos {
                    HStack(spacing: Theme.Metric.gap) {
                        Card(title: "已保存初始化位置", icon: "pin.fill") {
                            KV(key: "MapId", value: "\(p.mapId)")
                            KV(key: "坐标", value: String(format: "%.2f, %.2f, %.2f", p.x, p.y, p.z))
                        }
                        Card(title: "当前角色实时坐标", icon: "location.circle.fill") {
                            if p.currentOk {
                                KV(key: "MapId", value: "\(p.currentMapId)")
                                KV(key: "坐标", value: String(format: "%.2f, %.2f, %.2f", p.currentX, p.currentY, p.currentZ))
                            } else {
                                Text(p.currentError.isEmpty ? "角色未进场景或未就绪" : p.currentError)
                                    .font(Theme.TypeStyle.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Card(title: "修改初始化位置", icon: "square.and.pencil") {
                    HStack(spacing: 8) {
                        TextField("MapId", text: $initMapId).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 90)
                        TextField("X", text: $initX).textFieldStyle(.roundedBorder).font(Theme.mono)
                        TextField("Y", text: $initY).textFieldStyle(.roundedBorder).font(Theme.mono)
                        TextField("Z", text: $initZ).textFieldStyle(.roundedBorder).font(Theme.mono)
                    }
                    HStack(spacing: 8) {
                        Button("保存设置") {
                            guard let m = Int(initMapId), let x = Double(initX), let y = Double(initY), let z = Double(initZ) else {
                                store.showNotice("请填写合法的 MapId 与 X/Y/Z 坐标", isError: true); return
                            }
                            Task { await store.saveInitPos(mapId: m, x: x, y: y, z: z) }
                        }
                        .buttonStyle(HIGProminentButtonStyle())
                        Button("清除初始化位置", role: .destructive) {
                            confirmClearInit = true
                        }
                        Spacer()
                    }
                }
            }
            .padding(Theme.Metric.windowPad)
        }
        .onAppear {
            Task {
                await store.refreshInitPos()
                if let p = store.initPos, initMapId.isEmpty {
                    initMapId = "\(p.currentOk ? p.currentMapId : p.mapId)"
                    initX = String(format: "%.2f", p.currentOk ? p.currentX : p.x)
                    initY = String(format: "%.2f", p.currentOk ? p.currentY : p.y)
                    initZ = String(format: "%.2f", p.currentOk ? p.currentZ : p.z)
                }
            }
        }
    }
}

// MARK: - 6. 物件与监控工作区

private enum MonitorSubTab: String, CaseIterable, Identifiable, Hashable {
    case entities = "物件 GM"
    case monitor = "实时监控"
    case llm = "LLM 动词"
    var id: String { rawValue }
}

private struct QagmMonitorWorkspace: View {
    @ObservedObject var store: QagmStore
    @State private var subTab: MonitorSubTab = .entities

    // Entity GM
    @State private var createTid = ""
    @State private var createNum = "1"
    @State private var stageRid = ""
    @State private var stageId = "1"
    @State private var stageClearData = false

    // Monitor filter
    @State private var monKindFilter = "all"

    // LLM
    @State private var llmVerb = ""
    @State private var llmSrcRid = ""
    @State private var llmTgtRid = ""
    @State private var llmExtra = ""
    @State private var llmFilterText = ""
    @State private var selectedVerbSeq: Int64? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HIGSegmentBar(items: MonitorSubTab.allCases, selection: $subTab, title: { $0.rawValue })
                Spacer()
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            Divider()

            switch subTab {
            case .entities: entitiesPane
            case .monitor: monitorPane
            case .llm: llmPane
            }
        }
    }

    private var entitiesPane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text("创建物件").font(.system(size: 11.5, weight: .semibold)).frame(width: 60, alignment: .leading)
                    TextField("物件 tid（global_物件_新表 A 列）", text: $createTid).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 180)
                    TextField("数量", text: $createNum).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 60)
                    Button("创建") {
                        let t = createTid.trimmingCharacters(in: .whitespaces)
                        let n = Int(createNum) ?? 1
                        guard !t.isEmpty else { store.showNotice("请填写物件 tid", isError: true); return }
                        Task {
                            _ = await store.sendSingleGm(kind: "server", command: "create_trigger_entity \(t) \(n)")
                            try? await Task.sleep(for: .milliseconds(300))
                            await store.refreshEntitiesOnce()
                        }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                    .controlSize(.small)

                    Spacer()

                    Toggle("1 秒自动刷新", isOn: $store.entitiesAutoRefresh)
                        .toggleStyle(.checkbox)
                        .font(Theme.TypeStyle.caption)
                    Button("刷新周围物件") {
                        Task { await store.refreshEntitiesOnce() }
                    }
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    Text("切换阶段").font(.system(size: 11.5, weight: .semibold)).frame(width: 60, alignment: .leading)
                    TextField("物件 rid（点击下方列表自动填入）", text: $stageRid).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 180)
                    TextField("阶段 ID", text: $stageId).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 72)
                    Toggle("清数据", isOn: $stageClearData).toggleStyle(.checkbox).font(Theme.TypeStyle.caption)
                    Button("切换 Stage") {
                        let r = stageRid.trimmingCharacters(in: .whitespaces)
                        let s = stageId.trimmingCharacters(in: .whitespaces)
                        guard !r.isEmpty, !s.isEmpty else { store.showNotice("请填写物件 rid 与阶段 ID", isError: true); return }
                        Task {
                            _ = await store.sendSingleGm(kind: "server", command: "set_entity_stage \(r) \(s) \(stageClearData ? 1 : 0)")
                        }
                    }
                    .controlSize(.small)
                    Spacer()
                }
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 10)
            .background(Theme.cardBackground.opacity(0.6))

            Divider()

            ScrollView {
                LazyVStack(spacing: 4) {
                    if store.entities.isEmpty {
                        HIGEmptyState(icon: "cube", title: "周围暂无交互物件", caption: "点击「刷新周围物件」读取 /npc/entities?maxDistance=0。")
                    } else {
                        ForEach(store.entities) { ent in
                            HStack(spacing: 8) {
                                Text("TID \(ent.tid)").font(Theme.monoSmall).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
                                Text(ent.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                Spacer()
                                Text("RID \(ent.rid)").font(Theme.monoSmall).foregroundStyle(.secondary)
                                Pill(text: "阶段 \(ent.stage)", color: .blue)
                                Pill(text: ent.interactable ? "可交互" : "不可交互", color: ent.interactable ? .green : .secondary)
                                Text("\(ent.distance)m").font(Theme.monoSmall).foregroundStyle(.secondary).frame(width: 42, alignment: .trailing)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .higHoverCard(cornerRadius: 6)
                            .onTapGesture { stageRid = ent.rid; createTid = "\(ent.tid)" }
                            .contextMenu {
                                Button("复制 RID") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(ent.rid, forType: .string)
                                }
                                Button("复制 TID") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("\(ent.tid)", forType: .string)
                                }
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .onAppear { store.startEntityPolling() }
        .onDisappear { store.stopEntityPolling() }
    }

    private var monitorPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if store.monitorRunning { store.stopMonitorPolling() } else { store.startMonitor() }
                } label: {
                    Label(store.monitorRunning ? "停止监控" : "开始监控", systemImage: store.monitorRunning ? "stop.fill" : "play.fill")
                }
                .buttonStyle(HIGProminentButtonStyle())
                .tint(store.monitorRunning ? .red : .accentColor)
                .controlSize(.small)

                Button("清空") { store.monitorItems.removeAll() }.controlSize(.small)
                Button("复制 TSV") {
                    let tsv = store.monitorItems.map { "\($0.seq)\t\($0.kindLabel)\t\($0.target)\t\($0.delta)\t\($0.after)" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tsv, forType: .string)
                }
                .controlSize(.small)

                Picker("", selection: $monKindFilter) {
                    Text("全部").tag("all")
                    Text("属性").tag("attr")
                    Text("货币").tag("money")
                    Text("道具").tag("item")
                }
                .labelsHidden()
                .frame(width: 90)
                .controlSize(.small)

                Spacer()
                Text("\(store.monitorItems.count) / 500 条").font(Theme.monoSmall).foregroundStyle(.secondary)
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            Divider()

            let rows = store.monitorItems.filter { monKindFilter == "all" || $0.kind.lowercased() == monKindFilter }
            if rows.isEmpty {
                HIGEmptyState(icon: "chart.xyaxis.line", title: "暂无实时监控记录", caption: "点击「开始监控」每 800ms 轮询角色属性、货币与道具变化。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Array(rows.suffix(500).reversed())) { item in
                            HStack(spacing: 8) {
                                Text(Self.formatEpoch(item.epochMs)).font(Theme.monoSmall).foregroundStyle(.tertiary).frame(width: 72, alignment: .leading)
                                Pill(text: item.kindLabel, color: .blue)
                                Text(item.target).font(Theme.mono).lineLimit(1)
                                Spacer()
                                Text(item.delta >= 0 ? "+\(item.delta)" : "\(item.delta)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(item.delta >= 0 ? Color.green : Color.red)
                                Text("→ \(item.after)")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 90, alignment: .trailing)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardBackground))
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private var llmPane: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    TextField("verb（动词）", text: $llmVerb).textFieldStyle(.roundedBorder).frame(width: 120)
                    TextField("srcRid", text: $llmSrcRid).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 130)
                    TextField("targetRid（可选）", text: $llmTgtRid).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 130)
                    TextField("附加参数 k=v", text: $llmExtra).textFieldStyle(.roundedBorder).font(Theme.mono)
                    Button("发送 llm_action") {
                        let v = llmVerb.trimmingCharacters(in: .whitespaces)
                        let s = llmSrcRid.trimmingCharacters(in: .whitespaces)
                        guard !v.isEmpty, !s.isEmpty else { store.showNotice("请填写 verb 与 srcRid", isError: true); return }
                        var cmd = "llm_action \(v) \(s)"
                        let t = llmTgtRid.trimmingCharacters(in: .whitespaces)
                        if !t.isEmpty { cmd += " target_rid=\(t)" }
                        let ex = llmExtra.trimmingCharacters(in: .whitespaces)
                        if !ex.isEmpty { cmd += " \(ex)" }
                        Task { _ = await store.sendSingleGm(kind: "server", command: cmd) }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    HIGSearchField(prompt: "过滤 NPC / Verb / RequestId…", text: $llmFilterText)
                        .frame(maxWidth: 280)
                    Spacer()
                    Button(store.llmPaused ? "恢复监听" : "暂停") {
                        Task { await store.toggleLlmPause() }
                    }
                    .controlSize(.small)
                    Button("清空") {
                        Task { await store.clearLlmVerbs() }
                    }
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            Divider()

            let low = llmFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let filtered = store.llmVerbs.filter {
                low.isEmpty || $0.sourceName.lowercased().contains(low) || $0.actionType.lowercased().contains(low) || $0.requestId.lowercased().contains(low) || $0.content.lowercased().contains(low)
            }

            if filtered.isEmpty {
                HIGEmptyState(icon: "sparkles", title: "暂无 LLM 动词记录", caption: "连接游戏后将每 800ms 拉取 /llm/verbs 动作执行流水。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filtered.reversed()) { v in
                            HStack(spacing: 8) {
                                Text(v.timestamp).font(Theme.monoSmall).foregroundStyle(.tertiary)
                                Pill(text: v.actionType, color: v.result == 0 ? .blue : .red)
                                Text("\(v.sourceName) → \(v.targetName)")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                Text(v.content)
                                    .font(Theme.TypeStyle.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer()
                                if v.result != 0 {
                                    Pill(text: "err \(v.result)", color: .red)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .higHoverCard(
                                cornerRadius: 6,
                                baseBorder: v.result != 0 ? Color.red.opacity(0.35) : Theme.border,
                                selected: selectedVerbSeq == v.seq
                            )
                            .onTapGesture { selectedVerbSeq = v.seq }
                        }
                    }
                    .padding(10)
                }
                if let sel = filtered.first(where: { $0.seq == selectedVerbSeq }) {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Verb 详情 · RequestId: \(sel.requestId) · Result: \(sel.result)")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Content: \(sel.content)\nReason: \(sel.reason)")
                            .font(Theme.monoSmall)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(10)
                    .background(Theme.cardBackground)
                }
            }
        }
        .onAppear { store.startLlmPolling() }
        .onDisappear { store.stopLlmPolling() }
    }

    private static func formatEpoch(_ ms: Int64) -> String {
        guard ms > 0 else { return "--" }
        let d = Date(timeIntervalSince1970: Double(ms) / 1000.0)
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: d)
    }
}

// MARK: - 7. 账号与环境工作区（账号 / 服务器时间 / 声音）

private struct QagmEnvWorkspace: View {
    @ObservedObject var store: QagmStore
    @State private var accountInput = ""
    @State private var dateFields: [Int] = []
    @State private var fastForwardSec = "60"

    // 角色属性设置 (CL 250232: playerattr)
    @State private var cultivationLevelInput = ""
    @State private var ageYearInput = ""
    @State private var danduInput = ""

    init(store: QagmStore) {
        self.store = store
        let comps = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(secondsFromGMT: 8 * 3600)!, from: Date())
        _dateFields = State(initialValue: [
            comps.year ?? 2026,
            comps.month ?? 12,
            comps.day ?? 4,
            comps.hour ?? 12,
            comps.minute ?? 0,
            comps.second ?? 0,
        ])
    }

    private var serverTimeDisplay: String {
        guard let st = store.status, st.serverTimeReady, let unix = Double(st.serverTimeUnix), unix > 0 else {
            return "未就绪"
        }
        let d = Date(timeIntervalSince1970: unix)
        let f = DateFormatter()
        f.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f.string(from: d) + " (UTC+8)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Metric.gap) {
                // Account Login
                Card(title: "账号登录与切换", icon: "person.crop.circle.badge.checkmark") {
                    HStack(spacing: 8) {
                        TextField("输入 ≤12 位账号 ID", text: $accountInput)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.mono)
                            .frame(width: 180)
                        Button("使用该账号登录") {
                            Task { await store.loginAccount(accountInput) }
                        }
                        .buttonStyle(HIGProminentButtonStyle())
                        .controlSize(.small)

                        Button("随机 ID") {
                            let len = Int.random(in: 9...12)
                            let first = String(Int.random(in: 1...9))
                            let rest = (1..<len).map { _ in String(Int.random(in: 0...9)) }.joined()
                            accountInput = first + rest
                        }
                        .controlSize(.small)

                        Button("登出当前角色") {
                            Task { _ = await store.sendSingleGm(kind: "client", command: "logout") }
                        }
                        .controlSize(.small)

                        Spacer()
                    }

                    if !store.accountHistory.isEmpty {
                        HStack(spacing: 6) {
                            Text("最近账号:").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 4) {
                                    ForEach(store.accountHistory, id: \.self) { acc in
                                        Button(acc) { accountInput = acc }
                                            .buttonStyle(HIGPushButtonStyle())
                                            .controlSize(.mini)
                                            .font(Theme.monoSmall)
                                    }
                                }
                            }
                            Button("清空") {
                                store.accountHistory = []
                                store.disk.saveAccounts([])
                            }
                            .controlSize(.mini)
                        }
                    }
                }

                // Player Attributes (CL 250232: 修为 / 寿元 / 丹毒 / 坐化无损复活)
                Card(title: "角色属性设置（修为 / 寿元 / 丹毒 / 坐化复活）", icon: "sparkles") {
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                        GridRow {
                            Text("修为等级").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            TextField("整数等级（set_level）", text: $cultivationLevelInput)
                                .textFieldStyle(.roundedBorder)
                                .font(Theme.mono)
                                .frame(width: 170)
                            Button("设置修为") {
                                let raw = cultivationLevelInput.trimmingCharacters(in: .whitespaces)
                                guard let lv = Int(raw), lv >= 0 else {
                                    store.showNotice("请输入有效的非负整数修为等级", isError: true)
                                    return
                                }
                                Task { _ = await store.sendSingleGm(kind: "server", command: "set_level \(lv)") }
                            }
                            .controlSize(.small)
                            Text("server: set_level <int>").font(Theme.monoSmall).foregroundStyle(.tertiary)
                        }
                        GridRow {
                            Text("寿元岁数").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            TextField("正整数岁数", text: $ageYearInput)
                                .textFieldStyle(.roundedBorder)
                                .font(Theme.mono)
                                .frame(width: 170)
                            Button("设置寿元") {
                                let raw = ageYearInput.trimmingCharacters(in: .whitespaces)
                                guard let yr = Int(raw), yr > 0 else {
                                    store.showNotice("寿元岁数需为正整数（> 0）", isError: true)
                                    return
                                }
                                Task { _ = await store.sendSingleGm(kind: "client", command: "playerattr set_age_year \(yr)") }
                            }
                            .controlSize(.small)
                            Text("client: playerattr set_age_year <岁>").font(Theme.monoSmall).foregroundStyle(.tertiary)
                        }
                        GridRow {
                            Text("丹毒数值").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            TextField("整数丹毒值", text: $danduInput)
                                .textFieldStyle(.roundedBorder)
                                .font(Theme.mono)
                                .frame(width: 170)
                            Button("设置丹毒") {
                                let raw = danduInput.trimmingCharacters(in: .whitespaces)
                                guard let dd = Int(raw) else {
                                    store.showNotice("请输入有效的整数丹毒值", isError: true)
                                    return
                                }
                                Task { _ = await store.sendSingleGm(kind: "client", command: "playerattr set_dandu \(dd)") }
                            }
                            .controlSize(.small)
                            Text("client: playerattr set_dandu <int>").font(Theme.monoSmall).foregroundStyle(.tertiary)
                        }
                        GridRow {
                            Text("坐化复活").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                            Button("坐化无损复活") {
                                Task { _ = await store.sendSingleGm(kind: "client", command: "playerattr zuohua_rebirth") }
                            }
                            .buttonStyle(HIGProminentButtonStyle())
                            .controlSize(.small)
                            Text("提示：渡劫坐化不是死亡，无需复活重登即可")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .gridCellColumns(2)
                        }
                    }
                }

                // Server Time
                Card(title: "服务器时间控制", icon: "clock.fill") {
                    HStack(spacing: 8) {
                        Text("当前服务器时间:").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                        Text(serverTimeDisplay).font(Theme.mono)
                        Spacer()
                        Button("刷新时间") {
                            Task { await store.refreshStatus(silent: false) }
                        }
                        .controlSize(.small)
                    }

                    HStack(spacing: 6) {
                        ForEach(["年", "月", "日", "时", "分", "秒"].indices, id: \.self) { idx in
                            let label = ["年", "月", "日", "时", "分", "秒"][idx]
                            HStack(spacing: 2) {
                                TextField(label, value: $dateFields[idx], format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .font(Theme.mono)
                                    .frame(width: idx == 0 ? 60 : 44)
                                Text(label).font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                        }
                        Button("快进到指定时间") {
                            let cmd = "fast_forward_to_datetime \(dateFields.map(String.init).joined(separator: " "))"
                            Task { await store.fastForwardServerTime(command: cmd) }
                        }
                        .controlSize(.small)
                        Spacer()
                    }

                    HStack(spacing: 8) {
                        Text("快进秒数:").font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                        TextField("60", text: $fastForwardSec).textFieldStyle(.roundedBorder).font(Theme.mono).frame(width: 90)
                        Button("快进指定秒数") {
                            let s = fastForwardSec.trimmingCharacters(in: .whitespaces)
                            guard !s.isEmpty, Int(s) != nil else {
                                store.showNotice("请输入整数秒数", isError: true); return
                            }
                            Task { await store.fastForwardServerTime(command: "fast_forward_by_seconds \(s)") }
                        }
                        .controlSize(.small)
                        Spacer()
                    }
                }

                // Sound
                Card(title: "声音设置 (Wwise SoundApi)", icon: "speaker.wave.2.fill") {
                    HStack(spacing: 12) {
                        ForEach([("BGM", "bgm"), ("音效 SFX", "sfx"), ("语音 Voice", "voice")], id: \.1) { item in
                            HStack(spacing: 6) {
                                Text(item.0).font(.system(size: 12, weight: .medium))
                                Button("静音") {
                                    Task { _ = await store.sendSingleGm(kind: "client", command: "mute \(item.1) 1") }
                                }
                                .controlSize(.small)
                                Button("恢复") {
                                    Task { _ = await store.sendSingleGm(kind: "client", command: "mute \(item.1) 0") }
                                }
                                .controlSize(.small)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wellBackground))
                        }
                        Spacer()
                        Button("全部静音") {
                            Task { _ = await store.sendSingleGm(kind: "client", command: "mute all 1") }
                        }
                        .controlSize(.small)
                        Button("全部恢复") {
                            Task { _ = await store.sendSingleGm(kind: "client", command: "mute all 0") }
                        }
                        .controlSize(.small)
                    }
                }
            }
            .padding(Theme.Metric.windowPad)
        }
    }
}
