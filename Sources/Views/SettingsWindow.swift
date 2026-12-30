import SwiftUI
import AppKit

/// 独立 Mac 适配页面（工作台侧栏「Mac 适配」）
struct RenderAdaptPageView: View {
    @EnvironmentObject var state: AppState
    @State private var focusAttentionToken: Int = 0

    private var targets: [InjectorTarget] { state.injectorTargets.scriptsWithMetaMerged }
    private var totalRules: Int {
        state.filePatchRows.reduce(0) { $0 + $1.patch.rules.count }
    }
    private var contentPending: Bool { targets.contains { $0.status == .drift || $0.status == .missing } }
    private var p4Pending: Bool { state.injectSummary.p4Known && !state.injectSummary.notInP4.isEmpty }
    private var patchPending: Bool { state.injectSummary.patchesPending > 0 }
    private var hasPatchConflict: Bool { !state.injectSummary.patchProblems.isEmpty }
    private var pending: Bool { contentPending || p4Pending || patchPending }
    private var needsAttention: Bool { pending || hasPatchConflict }
    private var busy: Bool { state.busy.contains(.injector) || state.busy.contains(.p4) }

    private var primaryTitle: String {
        if contentPending { return "注入到工程" }
        if p4Pending { return "补加到 CL" }
        if patchPending { return "立即打补丁" }
        if hasPatchConflict { return "查看锚点冲突" }
        return "已全部就绪"
    }

    private var primaryIcon: String {
        if pending { return "square.and.arrow.down" }
        if hasPatchConflict { return "exclamationmark.triangle.fill" }
        return "checkmark.circle.fill"
    }

    var body: some View {
        VStack(spacing: 0) {
            HIGPageHeader(
                title: "Mac 适配",
                subtitle: "\(targets.count) 个托管脚本 · \(state.filePatchRows.count) 个工程补丁（\(totalRules) 处规则）· 自动纳入 P4 CL",
                icon: "cpu",
                iconColor: .purple
            ) {
                HStack(spacing: 8) {
                    if busy {
                        ProgressView().controlSize(.mini)
                        Text("核实中…")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    } else if let at = state.injectorCheckedAt {
                        Text("核实于 \(InjectSettings.timeFmt.string(from: at))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        state.refreshP4()
                        state.refreshInjector(withP4: true)
                    } label: {
                        Label("刷新核实", systemImage: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(busy)

                    Button {
                        if pending {
                            state.applyInnerSafe()
                        } else if hasPatchConflict {
                            focusAttentionToken += 1
                        }
                    } label: {
                        if state.busy.contains(.apply) {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label(primaryTitle, systemImage: primaryIcon)
                                .font(.system(size: 11))
                        }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!needsAttention || state.unityProjectPath.isEmpty || state.busy.contains(.apply))
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Metric.gap) {
                    InjectSettings(focusAttentionToken: focusAttentionToken)
                }
                .padding(Theme.Metric.windowPad)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear {
            if state.p4Env.user.isEmpty { state.refreshP4() }
            if state.injectorCheckedAt == nil { state.refreshInjector() }
        }
    }
}

/// 统一设置页面（工作台侧栏「设置」— 顶部分段切换，消除嵌套双侧栏）
struct SettingsPageView: View {
    @EnvironmentObject var state: AppState
    @State private var hasLoadedOnce: Bool = false

    private static let settingTabs: [SettingsSection] = [.general, .perforce, .cleanup, .about]

    var body: some View {
        let activeTab: SettingsSection = Self.settingTabs.contains(state.activeSettingsTab)
            ? state.activeSettingsTab : .general

        VStack(spacing: 0) {
            HIGPageHeader(
                title: "设置",
                subtitle: activeTab.caption,
                icon: "gearshape.fill",
                iconColor: .secondary
            ) {
                HIGSegmentBar(
                    items: Self.settingTabs,
                    selection: Binding(
                        get: { activeTab },
                        set: { state.activeSettingsTab = $0 }
                    ),
                    title: { $0.title }
                )
            }

            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Metric.gap) {
                    switch activeTab {
                    case .general: GeneralSettings()
                    case .perforce: PerforceSettings()
                    case .inject: InjectSettings()
                    case .cleanup: CleanupSettings()
                    case .about: AboutSettings()
                    }
                }
                .padding(Theme.Metric.windowPad)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onAppear {
            guard !hasLoadedOnce else { return }
            hasLoadedOnce = true
            if state.p4Env.user.isEmpty { state.refreshP4() }
            state.refreshSnapshotSizes()
            state.refreshUnityTmpSizes()
        }
    }
}

/// 保留 SettingsWindow 类型，供旧引用兼容
struct SettingsWindow: View {
    @EnvironmentObject var state: AppState
    @State private var section: SettingsSection = .inject

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Metric.gap) {
                    Text(section.title)
                        .font(.system(size: 18, weight: .semibold))
                    Text(section.caption)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)
                    content
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 760, minHeight: 520)
        .onAppear {
            if state.p4Env.user.isEmpty { state.refreshP4() }
            state.refreshInjector()
            state.refreshSnapshotSizes()
            state.refreshUnityTmpSizes()
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(SettingsSection.allCases) { s in
                Button {
                    section = s
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: s.icon)
                            .font(.system(size: 12))
                            .frame(width: 18)
                        Text(s.title)
                            .font(.system(size: 13))
                        Spacer()
                        if let badge = badge(for: s) {
                            Circle().fill(badge).frame(width: 6, height: 6)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .higHoverRow(selected: section == s, cornerRadius: 6, paintSelected: true)
                    .foregroundStyle(section == s ? Color.accentColor : Color.primary)
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Text("XYY_Mac_Helper v\(Updater.currentVersion())")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)
        }
        .padding(10)
        .frame(width: 180)
        .background(Color(nsColor: .underPageBackgroundColor).opacity(0.5))
    }

    /// 侧边栏小红点：需要你处理的地方
    private func badge(for s: SettingsSection) -> Color? {
        switch s {
        case .inject:
            return state.injectorTargets.contains { $0.status != .inSync } ? .orange : nil
        case .perforce:
            return state.p4Error != nil ? .red : nil
        case .general:
            return state.unityProjectPath.isEmpty || state.unityEditorBinary.isEmpty ? .orange : nil
        case .about:
            if case .available = state.updateStatus { return .blue }
            return nil
        default:
            return nil
        }
    }

    @ViewBuilder
    private var content: some View {
        switch section {
        case .general: GeneralSettings()
        case .perforce: PerforceSettings()
        case .inject: InjectSettings()
        case .cleanup: CleanupSettings()
        case .about: AboutSettings()
        }
    }
}

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case inject, general, perforce, cleanup, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "Unity"
        case .perforce: return "Perforce"
        case .inject: return "渲染适配"
        case .cleanup: return "清理"
        case .about: return "关于与更新"
        }
    }

    var icon: String {
        switch self {
        case .general: return "cube"
        case .perforce: return "point.3.connected.trianglepath.dotted"
        case .inject: return "cpu"
        case .cleanup: return "trash"
        case .about: return "info.circle"
        }
    }

    var caption: String {
        switch self {
        case .general: return "工程与 Editor 路径。卡死监控和注入都依赖这里。"
        case .perforce: return "只做 checkout（add / edit），从不提交。注入的文件放进下面选的 CL，防止一次同步就被清掉。"
        case .inject: return "把 Metal 运行时适配脚本写进工程。真源在 App 里，工程里的是副本。"
        case .cleanup: return "监控快照和 Unity 临时文件会越积越多，在这里回收。"
        case .about: return "版本、更新与数据位置。"
        }
    }
}

// MARK: - Unity

struct GeneralSettings: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Card(title: "路径", icon: "folder") {
            PathRow(label: "Unity 工程", path: $state.unityProjectPath, kind: .directory,
                    placeholder: "…/client/unity")
            PathRow(label: "Unity Editor", path: $state.unityEditorBinary, kind: .file,
                    placeholder: "/Applications/Unity/Unity.app/Contents/MacOS/Unity")
            if !state.unityProjectPath.isEmpty && !FileManager.default.fileExists(atPath: state.unityProjectPath + "/Assets") {
                Notice(icon: "exclamationmark.triangle.fill", color: .orange,
                       text: "这个目录下没有 Assets/，看起来不是 Unity 工程根目录。")
            }
        }
    }
}

// MARK: - Perforce

struct PerforceSettings: View {
    @EnvironmentObject var state: AppState
    @State private var showNewCL = false
    @State private var newCLDescription = "[Mac 适配] XYY_Mac_Helper"
    @State private var manualClientEntry = false

    private var selectedClientInfo: P4ClientInfo? {
        state.p4Clients.first { $0.name.caseInsensitiveCompare(state.p4Client) == .orderedSame }
    }

    private var suggestedUnityPath: String? {
        guard let info = selectedClientInfo, info.isLocalHost, !info.root.isEmpty else { return nil }
        let candidate = (info.root as NSString).appendingPathComponent("client/unity")
        guard FileManager.default.fileExists(atPath: (candidate as NSString).appendingPathComponent("Assets")) else {
            return nil
        }
        let cur = URL(fileURLWithPath: state.unityProjectPath).standardizedFileURL.path
        let cand = URL(fileURLWithPath: candidate).standardizedFileURL.path
        return cur == cand ? nil : cand
    }

    var body: some View {
        Card(title: "连接", icon: "network") {
            MiniButton(icon: "arrow.clockwise", help: "重新读取") { state.refreshP4(forceClients: true) }
        } content: {
            PathRow(label: "p4 程序", path: $state.p4Binary, kind: .file,
                    placeholder: P4Runtime.bundledBinaryPath() != nil ? "留空即使用 App 内置 p4（免外部安装）" : "/usr/local/bin/p4")
            if P4Runtime.bundledBinaryPath() != nil {
                HStack(spacing: 6) {
                    Spacer().frame(width: 96)
                    if P4Runtime.isUsingBundled(configured: state.p4Binary) {
                        Pill(text: "已启用 App 内置 p4（免外部安装）", color: .green)
                    } else {
                        Pill(text: "使用自定义 p4", color: .secondary)
                        Button("恢复内置") { state.p4Binary = "" }
                            .controlSize(.mini)
                    }
                    Spacer()
                }
            }
            field("服务器", text: $state.p4Port, placeholder: "host:1666")
            workspacePickerRow
            field("用户", text: $state.p4User, placeholder: "P4 用户名")
            HStack(spacing: 8) {
                label("密码")
                SecureField("填入即可脱离外部 p4 login（推荐）", text: $state.p4Password)
                    .font(Theme.mono)
                    .textFieldStyle(.roundedBorder)
            }

            Divider().padding(.vertical, 2)

            if let err = state.p4Error {
                Notice(icon: "xmark.octagon.fill", color: .red, text: err)
            } else {
                HStack(spacing: 6) {
                    StatusDot(on: !state.p4Env.user.isEmpty, size: 8)
                    Text(state.p4Env.user.isEmpty ? "未连接" : "\(state.p4Env.user) @ \(state.p4Env.client)")
                        .font(Theme.mono)
                    if !state.p4Env.serverAddress.isEmpty {
                        Pill(text: state.p4Env.serverAddress)
                    }
                    Pill(
                        text: state.p4Password.isEmpty ? "依赖外部 ticket" : "内置凭据直连",
                        color: state.p4Password.isEmpty ? .orange : .green
                    )
                    Spacer()
                }
            }
        }

        Card(title: "注入用的 Changelist", icon: "tray.full") {
            HStack(spacing: 8) {
                Picker("", selection: $state.defaultChangelist) {
                    Text("（未选择）").tag("")
                    ForEach(state.changelists) { cl in
                        Text(cl.label).tag(cl.id)
                    }
                    if !state.defaultChangelist.isEmpty
                        && !state.changelists.contains(where: { $0.id == state.defaultChangelist }) {
                        Text("\(state.defaultChangelist)（手填）").tag(state.defaultChangelist)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 420)
                Button("新建…") { showNewCL = true }
                    .disabled(state.busy.contains(.p4) || state.p4Error != nil)
                Spacer()
            }
            Text("带 ★ 的是描述里含「Mac 适配」的 CL。不选也可以：注入时会自动找一个，没有就新建。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if let err = state.newChangelistError {
                Notice(icon: "xmark.octagon.fill", color: .red, text: err)
            }
        }
        .sheet(isPresented: $showNewCL) { newCLSheet }
        .onAppear {
            if state.p4Clients.isEmpty && !state.p4ClientsLoading {
                state.refreshP4Clients(force: false)
            }
        }
    }

    @ViewBuilder
    private var workspacePickerRow: some View {
        let localClients = state.p4Clients.filter(\.isLocalHost)
        let remoteClients = state.p4Clients.filter { !$0.isLocalHost }
        let usePicker = !manualClientEntry && !state.p4Clients.isEmpty

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                label("Workspace")
                if usePicker {
                    Picker("", selection: Binding(
                        get: { state.p4Client },
                        set: { newVal in
                            if newVal == "__manual__" {
                                manualClientEntry = true
                            } else {
                                state.p4Client = newVal
                                state.refreshP4(forceClients: false)
                            }
                        }
                    )) {
                        if state.p4Client.isEmpty {
                            Text("（请选择 Workspace）").tag("")
                        } else if !state.p4Clients.contains(where: { $0.name == state.p4Client }) {
                            Text("\(state.p4Client)（当前值）").tag(state.p4Client)
                        }
                        if !localClients.isEmpty {
                            Section("本机 Workspace") {
                                ForEach(localClients) { item in
                                    Text(item.pickerLabel).tag(item.name)
                                }
                            }
                        }
                        if !remoteClients.isEmpty {
                            Section("其他机器 Workspace") {
                                ForEach(remoteClients) { item in
                                    Text(item.pickerLabel).tag(item.name)
                                }
                            }
                        }
                        Divider()
                        Text("手动输入其他名称…").tag("__manual__")
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                } else {
                    TextField("MyMacWorkspace", text: $state.p4Client)
                        .font(Theme.mono)
                        .textFieldStyle(.roundedBorder)
                    if !state.p4Clients.isEmpty {
                        Button("下拉选择") { manualClientEntry = false }
                            .controlSize(.small)
                            .fixedSize()
                    }
                }

                Button {
                    state.refreshP4Clients(force: true)
                } label: {
                    if state.p4ClientsLoading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                }
                .controlSize(.small)
                .help("刷新当前用户名下的 Perforce Workspace 列表")
                .disabled(state.p4ClientsLoading)
            }

            if let info = selectedClientInfo {
                HStack(spacing: 6) {
                    Spacer().frame(width: 96)
                    Pill(text: info.streamShort, color: .blue)
                    Pill(
                        text: info.isLocalHost ? "本机" : (info.host.isEmpty ? "跨机" : info.host),
                        color: info.isLocalHost ? .green : .orange
                    )
                    Text(Theme.shortenPath(info.root, keep: 3))
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(info.root)
                    Spacer()
                }
            } else if let cErr = state.p4ClientsError, !cErr.isEmpty {
                HStack(spacing: 6) {
                    Spacer().frame(width: 96)
                    Text("拉取列表失败（已回退手填）：\(cErr)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                    Spacer()
                }
            }

            if let unityCand = suggestedUnityPath {
                HStack(spacing: 8) {
                    Spacer().frame(width: 96)
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 11))
                        .foregroundStyle(.blue)
                    Text("检测到该 Workspace 下有 Unity 工程：\(Theme.shortenPath(unityCand, keep: 3))")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("同步 Unity 路径") {
                        state.unityProjectPath = unityCand
                        state.refreshInjector()
                    }
                    .controlSize(.mini)
                    .fixedSize()
                }
            }
        }
    }

    private func label(_ t: String) -> some View {
        Text(t)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(width: 96, alignment: .leading)
    }

    private func field(_ t: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 8) {
            label(t)
            TextField(placeholder, text: text)
                .font(Theme.mono)
                .textFieldStyle(.roundedBorder)
        }
    }

    private var newCLSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("新建 Changelist").font(.system(size: 15, weight: .semibold))
            Text("只创建 pending CL，不会提交。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextField("描述", text: $newCLDescription)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消") { showNewCL = false }
                Button("创建") {
                    let desc = newCLDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !desc.isEmpty else { return }
                    state.createChangelist(description: desc)
                    showNewCL = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newCLDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Mac 适配模块面板（分组折叠 + 搜索 + 状态筛选）

enum AdaptFilterMode: String, CaseIterable, Identifiable, Hashable {
    case all = "全部"
    case attention = "待处理"
    case scripts = "托管脚本"
    case patches = "工程补丁"
    var id: String { rawValue }
}

struct InjectSettings: View {
    var focusAttentionToken: Int = 0
    @EnvironmentObject var state: AppState
    @State private var filter: AdaptFilterMode = .all
    @State private var query: String = ""
    @State private var expandedPacks: Set<String> = []
    @State private var initializedExpansion = false
    @State private var showNotes = false

    private var targets: [InjectorTarget] { state.injectorTargets.scriptsWithMetaMerged }
    private var summary: InjectSummary { state.injectSummary }
    private var patchRows: [FilePatchRow] { state.filePatchRows }

    private var scriptIssueCount: Int {
        targets.filter { targetNeedsAttention($0) }.count
    }

    private var patchIssueCount: Int {
        patchRows.filter { $0.status != .applied }.count
    }

    private var totalItemsCount: Int { targets.count + patchRows.count }
    private var totalAttentionCount: Int { scriptIssueCount + patchIssueCount }

    private var qLower: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var visibleScripts: [InjectorTarget] {
        guard filter == .all || filter == .attention || filter == .scripts else { return [] }
        return targets.filter { t in
            if filter == .attention && !targetNeedsAttention(t) { return false }
            if !qLower.isEmpty {
                let hay = "\(t.basename) \(t.relativePath) \(purpose(t.basename))".lowercased()
                if !hay.contains(qLower) { return false }
            }
            return true
        }
    }

    private var visiblePatchGroups: [(meta: PatchPackMeta, rows: [FilePatchRow])] {
        guard filter == .all || filter == .attention || filter == .patches else { return [] }
        let grouped = Dictionary(grouping: patchRows) { $0.patch.packName }
        let orderedNames = AdaptationCatalog.sortPackNames(Array(grouped.keys))
        var result: [(meta: PatchPackMeta, rows: [FilePatchRow])] = []
        for packName in orderedNames {
            let meta = AdaptationCatalog.packMeta(for: packName)
            let rows = (grouped[packName] ?? []).filter { row in
                if filter == .attention && row.status == .applied { return false }
                if !qLower.isEmpty {
                    let desc = AdaptationCatalog.description(for: row.patch)
                    let hay = "\(row.patch.basename) \(row.patch.relativePath) \(desc) \(meta.title)".lowercased()
                    if !hay.contains(qLower) { return false }
                }
                return true
            }
            if !rows.isEmpty {
                result.append((meta: meta, rows: rows))
            }
        }
        return result
    }

    private var visibleRuntimeScripts: [InjectorTarget] {
        visibleScripts.filter { $0.group == .runtime }
    }

    private var visibleEditorMcpScripts: [InjectorTarget] {
        visibleScripts.filter { $0.group == .editorMcp }
    }

    private var isForceExpanded: Bool {
        !qLower.isEmpty || filter == .attention
    }

    private var allGroupKeys: [String] {
        var keys: [String] = []
        if !visibleRuntimeScripts.isEmpty { keys.append(AdaptationCatalog.runtimeScriptsKey) }
        if !visibleEditorMcpScripts.isEmpty { keys.append(AdaptationCatalog.editorMcpToolsKey) }
        return keys + visiblePatchGroups.map { $0.meta.packName }
    }

    var body: some View {
        // 状态摘要条 + P4 / 路径提醒
        HStack(spacing: 8) {
            InjectStatusPills(summary: summary,
                              syncedCount: targets.filter { $0.status == .inSync }.count,
                              total: targets.count)
            Spacer()
            Text("共 \(targets.count + patchRows.count) 项托管文件")
                .font(Theme.TypeStyle.caption)
                .foregroundStyle(.secondary)
        }

        if state.unityProjectPath.isEmpty {
            Notice(icon: "exclamationmark.triangle.fill", color: .orange,
                   text: "请先在「设置 → Unity」里设置工程路径。")
        } else if let err = summary.p4Error {
            Notice(icon: "exclamationmark.triangle.fill", color: .orange,
                   text: "连不上 P4，无法确认文件是否在 CL 里：\(err)")
        } else if summary.p4Known && !summary.notInP4.isEmpty && !targets.contains(where: { $0.status != .inSync }) {
            Notice(icon: "exclamationmark.triangle.fill", color: .red,
                   text: "有 \(summary.notInP4.count) 个脚本在磁盘上但未纳入 P4 CL，下次 sync / clean 会被删掉。")
        }

        // 上次执行结果（可关闭）
        if !state.lastApplyResults.isEmpty {
            Card(title: "上次同步与补丁结果", icon: "list.bullet.rectangle") {
                Button("收起") {
                    state.lastApplyResults = []
                }
                .controlSize(.mini)
            } content: {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(state.lastApplyResults) { r in
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(r.ok ? Color.green : Color.red)
                            Text(r.basename).font(Theme.mono)
                            Text(r.action)
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(2)
                        }
                    }
                }
            }
        }

        // 搜索 + 状态分段筛选 + 全展/全折
        HStack(spacing: 10) {
            HIGSearchField(prompt: "搜索文件名 / 路径 / 模块用途…", text: $query)
                .frame(minWidth: 180, maxWidth: 320)

            Spacer(minLength: 8)

            HIGSegmentBar(
                items: AdaptFilterMode.allCases,
                selection: $filter,
                title: { $0.rawValue },
                badge: { mode in
                    switch mode {
                    case .all: return totalItemsCount
                    case .attention: return totalAttentionCount > 0 ? totalAttentionCount : nil
                    case .scripts: return targets.count
                    case .patches: return patchRows.count
                    }
                }
            )

            HStack(spacing: 2) {
                MiniButton(icon: "rectangle.expand.vertical", help: "全部展开") {
                    expandedPacks = Set(allGroupKeys)
                }
                MiniButton(icon: "rectangle.compress.vertical", help: "全部折叠") {
                    expandedPacks.removeAll()
                }
            }
        }

        // 6 大模块卡片列表
        if visibleScripts.isEmpty && visiblePatchGroups.isEmpty {
            HIGEmptyState(
                icon: filter == .attention ? "checkmark.seal.fill" : "magnifyingglass",
                iconColor: filter == .attention ? .green : .secondary,
                title: filter == .attention ? "全部 \(totalItemsCount) 项 Mac 适配均已生效" : "没有匹配的适配条目",
                caption: filter == .attention ? "\(targets.count) 个托管脚本与 \(patchRows.count) 个跨平台补丁文件均与真源一致。" : "请尝试修改搜索关键词或切换筛选类别。"
            )
            .frame(minHeight: 220)
        } else {
            VStack(spacing: 10) {
                if !visibleRuntimeScripts.isEmpty {
                    scriptGroupCard(
                        key: AdaptationCatalog.runtimeScriptsKey,
                        title: "Metal 运行时脚本",
                        subtitle: "Assets/scripts/Performance/ · 运行时兜底、画质封顶与 VG 投影修复",
                        icon: "cpu",
                        accent: .purple,
                        list: visibleRuntimeScripts
                    )
                }

                if !visibleEditorMcpScripts.isEmpty {
                    scriptGroupCard(
                        key: AdaptationCatalog.editorMcpToolsKey,
                        title: "Unity MCP 扩展工具",
                        subtitle: "Assets/Editor/MCPTools/ · Timeline 官方导出与 AI 友好扩展（增量验错 / 紧凑 BT / 资产检视 / Timeline 读写）",
                        icon: "puzzlepiece.extension.fill",
                        accent: .indigo,
                        list: visibleEditorMcpScripts
                    )
                }

                ForEach(visiblePatchGroups, id: \.meta.packName) { group in
                    patchPackGroupCard(meta: group.meta, rows: group.rows)
                }
            }
        }

        // 可折叠说明，减少常驻噪音
        DisclosureGroup(isExpanded: $showNotes) {
            VStack(alignment: .leading, spacing: 4) {
                bullet("Editor 里只跑运行时修复（Metal buffer 兜底、VG 修复），画质档位等只在打包版生效——Editor 改了会被 Unity 写回资产。")
                bullet("运行时脚本连同固定 GUID 的 .meta 一起写入并 p4 add 进 CL；工程补丁仅对受控锚点做精确替换并自动 p4 edit，绝不覆盖他人新代码。")
                bullet("注入或打补丁完成后，切回 Unity 或触发刷新等待编译通过即可生效。")
            }
            .padding(.top, 6)
        } label: {
            Text("说明与注意事项")
                .font(Theme.TypeStyle.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
        .onAppear {
            syncDefaultExpansion(force: false)
        }
        .onChange(of: patchRows.count) { _, _ in
            syncDefaultExpansion(force: false)
        }
        .onChange(of: focusAttentionToken) { _, _ in
            filter = .attention
            query = ""
            syncDefaultExpansion(force: true)
        }
    }

    @ViewBuilder
    private func scriptGroupCard(
        key: String,
        title: String,
        subtitle: String,
        icon symbol: String,
        accent: Color,
        list: [InjectorTarget]
    ) -> some View {
        let issues = list.filter { targetNeedsAttention($0) }.count
        let isOpen = isForceExpanded || expandedPacks.contains(key)

        VStack(spacing: 0) {
            Button {
                toggleGroup(key)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 22, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(accent.opacity(0.12)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(subtitle)
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Pill(text: "\(list.count) 脚本", color: .secondary)
                    if issues > 0 {
                        Pill(text: "\(issues) 项待处理", color: .orange)
                    } else {
                        Pill(text: "全部一致", color: .green)
                    }
                }
                .padding(.horizontal, Theme.Metric.cardPad)
                .padding(.vertical, 10)
                .higHoverRow()
            }
            .buttonStyle(.plain)

            if isOpen {
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { idx, t in
                        HStack(spacing: 8) {
                            Image(systemName: icon(t.status))
                                .font(.system(size: 12))
                                .foregroundStyle(color(t.status))
                                .frame(width: 16)
                            Text(t.basename)
                                .font(Theme.mono)
                            Text(purpose(t.basename))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Pill(text: label(t.status), color: color(t.status))
                            p4Pill(for: t)
                        }
                        .padding(.horizontal, Theme.Metric.cardPad)
                        .padding(.vertical, 7)
                        if idx < list.count - 1 { Divider().padding(.leading, Theme.Metric.cardPad) }
                    }
                }
            }
        }
        .background(Theme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous)
                .strokeBorder(issues > 0 ? Color.orange.opacity(0.35) : Theme.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func patchPackGroupCard(meta: PatchPackMeta, rows: [FilePatchRow]) -> some View {
        let conflicts = rows.filter { if case .conflict = $0.status { return true }; return false }.count
        let pendings = rows.filter { $0.status.isPending }.count
        let totalRules = rows.reduce(0) { $0 + $1.patch.rules.count }
        let isOpen = isForceExpanded || expandedPacks.contains(meta.packName)
        let accent: Color = conflicts > 0 ? .red : (pendings > 0 ? .orange : .blue)

        VStack(spacing: 0) {
            Button {
                toggleGroup(meta.packName)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: meta.icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 22, height: 22)
                        .background(RoundedRectangle(cornerRadius: 6).fill(accent.opacity(0.12)))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(meta.title)
                            .font(.system(size: 12.5, weight: .semibold))
                        Text(meta.subtitle)
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Pill(text: "\(rows.count) 文件 · \(totalRules) 规则", color: .secondary)
                    if conflicts > 0 {
                        Pill(text: "\(conflicts) 项冲突", color: .red)
                    } else if pendings > 0 {
                        Pill(text: "\(pendings) 项待打", color: .orange)
                    } else {
                        Pill(text: "全部生效", color: .green)
                    }
                }
                .padding(.horizontal, Theme.Metric.cardPad)
                .padding(.vertical, 10)
                .higHoverRow()
            }
            .buttonStyle(.plain)

            if isOpen {
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { idx, row in
                        HStack(spacing: 8) {
                            Image(systemName: patchIcon(row.status))
                                .font(.system(size: 12))
                                .foregroundStyle(patchColor(row.status))
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1.5) {
                                HStack(spacing: 6) {
                                    Text(row.patch.basename)
                                        .font(Theme.mono)
                                    Text(AdaptationCatalog.description(for: row.patch))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Text(row.patch.relativePath)
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .help(row.patch.relativePath)
                            }
                            Spacer(minLength: 8)
                            Pill(text: "\(row.patch.rules.count) 规则", color: .secondary)
                            Pill(text: patchLabel(row.status), color: patchColor(row.status))
                                .help(patchTooltip(row.status))
                        }
                        .padding(.horizontal, Theme.Metric.cardPad)
                        .padding(.vertical, 7)
                        if idx < rows.count - 1 { Divider().padding(.leading, Theme.Metric.cardPad) }
                    }
                }
            }
        }
        .background(Theme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metric.cardRadius, style: .continuous)
                .strokeBorder(conflicts > 0 ? Color.red.opacity(0.35) : (pendings > 0 ? Color.orange.opacity(0.35) : Theme.border), lineWidth: 1)
        )
    }

    private func targetNeedsAttention(_ t: InjectorTarget) -> Bool {
        if t.status != .inSync { return true }
        let states = [state.injectorP4[t.relativePath], state.injectorP4[t.relativePath + ".meta"]].compactMap { $0 }
        if states.contains(where: { $0 == .untracked || $0 == .unknown }) { return true }
        return false
    }

    private func toggleGroup(_ key: String) {
        withAnimation(.easeInOut(duration: 0.16)) {
            if expandedPacks.contains(key) {
                expandedPacks.remove(key)
            } else {
                expandedPacks.insert(key)
            }
        }
    }

    private func syncDefaultExpansion(force: Bool) {
        guard !initializedExpansion || force else { return }
        if patchRows.isEmpty && targets.isEmpty { return }
        initializedExpansion = true
        var autoOpen = Set<String>()
        if targets.contains(where: { $0.group == .runtime && targetNeedsAttention($0) }) {
            autoOpen.insert(AdaptationCatalog.runtimeScriptsKey)
        }
        if targets.contains(where: { $0.group == .editorMcp && targetNeedsAttention($0) }) {
            autoOpen.insert(AdaptationCatalog.editorMcpToolsKey)
        }
        for row in patchRows where row.status != .applied {
            autoOpen.insert(row.patch.packName)
        }
        expandedPacks = autoOpen
    }

    private func patchTooltip(_ s: FilePatchStatus) -> String {
        switch s {
        case .applied: return "所有锚点规则均已生效"
        case .pending: return "尚未应用此补丁，点击顶部按钮可一键注入"
        case .partial: return "部分规则已生效，仍有规则待应用"
        case .conflict(let msg): return msg
        }
    }

    static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    private func bullet(_ t: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("·").foregroundStyle(.secondary)
            Text(t).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func patchIcon(_ s: FilePatchStatus) -> String {
        switch s {
        case .applied: return "checkmark.circle.fill"
        case .pending, .partial: return "square.and.arrow.down"
        case .conflict: return "exclamationmark.triangle.fill"
        }
    }

    private func patchColor(_ s: FilePatchStatus) -> Color {
        switch s {
        case .applied: return .green
        case .pending, .partial: return .orange
        case .conflict: return .red
        }
    }

    private func patchLabel(_ s: FilePatchStatus) -> String {
        switch s {
        case .applied: return "已打补丁"
        case .pending: return "待打补丁"
        case .partial: return "部分已打"
        case .conflict: return "锚点冲突"
        }
    }

    /// 某个脚本（连同它的 .meta）在 P4 里的状态
    @ViewBuilder
    private func p4Pill(for t: InjectorTarget) -> some View {
        let states = [state.injectorP4[t.relativePath], state.injectorP4[t.relativePath + ".meta"]].compactMap { $0 }
        if states.isEmpty {
            Pill(text: "P4 ?", color: .secondary)
        } else if states.contains(where: { $0 == .untracked || $0 == .unknown }) {
            Pill(text: "未进 CL", color: .red)
        } else if case .opened(let cl, _)? = states.first {
            Pill(text: cl == "default" ? "default" : "CL \(cl)", color: cl == "default" ? .orange : .secondary)
        } else {
            Pill(text: "depot", color: .secondary)
        }
    }

    private func purpose(_ name: String) -> String {
        switch name {
        case "MacGPUSafeGuard.cs": return "入口"
        case "MacGPUConfig.cs": return "配置"
        case "MacMetalBufferGuard.cs": return "Metal 丢 draw 兜底"
        case "MacQualityProfile.cs": return "画质档位封顶"
        case "MacVgGpuVpFixFeature.cs": return "VG 投影修复"
        case "TimelineExportTool.cs": return "常驻 Timeline→TimeAction 官方 MCP 导出（免域重载）"
        case "McpAiHelperTools.cs": return "AI 友好扩展（增量验错 / 紧凑 BT / 资产检视 / Timeline 安全写）"
        default: return ""
        }
    }

    private func icon(_ s: FileStatus) -> String {
        switch s {
        case .inSync: return "checkmark.circle.fill"
        case .drift: return "arrow.triangle.2.circlepath.circle.fill"
        case .missing: return "plus.circle.fill"
        case .templateMissing: return "questionmark.circle.fill"
        }
    }

    private func color(_ s: FileStatus) -> Color {
        switch s {
        case .inSync: return .green
        case .drift: return .orange
        case .missing: return .blue
        case .templateMissing: return .secondary
        }
    }

    private func label(_ s: FileStatus) -> String {
        switch s {
        case .inSync: return "一致"
        case .drift: return "有差异"
        case .missing: return "未注入"
        case .templateMissing: return "缺模板"
        }
    }
}

// MARK: - 清理

struct CleanupSettings: View {
    @EnvironmentObject var state: AppState
    @State private var confirmAll = false
    @State private var confirmTmp = false

    private var snap: SnapshotSizes { state.snapshotSizes }
    private var tmp: UnityTmpSizes { state.unityTmpSizes }

    var body: some View {
        Card(title: "监控快照", icon: "camera.metering.matrix") {
            MiniButton(icon: "folder", help: "在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([AppPaths.supportDir.appendingPathComponent("snapshots")])
            }
            MiniButton(icon: "arrow.clockwise", help: "重新统计") { state.refreshSnapshotSizes() }
        } content: {
            SizeHeadline(bytes: snap.formatted(snap.totalBytes), count: snap.totalCount)
            row("超过 7 天", snap.formatted(snap.olderThan7DaysBytes), snap.olderThan7DaysCount) {
                state.deleteSnapshotsOlderThan7Days()
            }
            row("超过 3 天", snap.formatted(snap.olderThan3DaysBytes), snap.olderThan3DaysCount) {
                state.deleteSnapshotsOlderThan3Days()
            }
            HStack {
                Spacer()
                DangerButton(title: "全部删除", systemImage: "trash", enabled: snap.totalCount > 0) {
                    confirmAll = true
                }
            }
            if !state.lastSnapshotDeleteSummary.isEmpty {
                Notice(icon: "checkmark.circle.fill", color: .green, text: state.lastSnapshotDeleteSummary)
            }
        }
        .confirmationDialog("删除全部监控快照？", isPresented: $confirmAll, titleVisibility: .visible) {
            Button("删除 \(snap.formatted(snap.totalBytes))", role: .destructive) { state.deleteAllSnapshots() }
        } message: {
            Text("快照是卡死时的 Editor.log 与进程采样，删了就没法事后排查。")
        }

        Card(title: "Unity 临时文件", icon: "doc.badge.gearshape") {
            MiniButton(icon: "arrow.clockwise", help: "重新统计") { state.refreshUnityTmpSizes() }
        } content: {
            SizeHeadline(bytes: tmp.formatted(tmp.totalBytes), count: tmp.totalCount)
            Text("进程采样（sample）文件和过大的 Unity 日志。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                DangerButton(title: "清理", systemImage: "trash", enabled: tmp.totalCount > 0) {
                    confirmTmp = true
                }
            }
            if !state.lastUnityTmpDeleteSummary.isEmpty {
                Notice(icon: "checkmark.circle.fill", color: .green, text: state.lastUnityTmpDeleteSummary)
            }
        }
        .confirmationDialog("清理 Unity 临时文件？", isPresented: $confirmTmp, titleVisibility: .visible) {
            Button("清理 \(tmp.formatted(tmp.totalBytes))", role: .destructive) { state.cleanUnityTmpFiles() }
        }
    }

    private func row(_ title: String, _ size: String, _ count: Int, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 12)).frame(width: 72, alignment: .leading)
            Text(count == 0 ? "—" : "\(size) · \(count) 项")
                .font(Theme.mono)
                .foregroundStyle(count == 0 ? .secondary : .primary)
            Spacer()
            Button("删除", action: action)
                .controlSize(.small)
                .disabled(count == 0)
        }
    }
}

private struct SizeHeadline: View {
    let bytes: String
    let count: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(count == 0 ? "0" : bytes)
                .font(.system(size: 22, weight: .semibold, design: .rounded))
            Text(count == 0 ? "没有可清理的内容" : "共 \(count) 项")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

// MARK: - 关于

struct AboutSettings: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        Card(title: "更新", icon: "arrow.down.circle") {
            HStack(spacing: 10) {
                AppMark()
                VStack(alignment: .leading, spacing: 2) {
                    Text("XYY_Mac_Helper").font(.system(size: 13, weight: .semibold))
                    Text("v\(Updater.currentVersion())").font(Theme.mono).foregroundStyle(.secondary)
                }
                Spacer()
                updateControl
            }
            if Updater.isAppTranslocated() {
                Notice(icon: "exclamationmark.triangle.fill", color: .orange,
                       text: "App 不在 /Applications 里（被系统隔离运行），无法自动更新。拖进 /Applications 后重开。")
            }
            if case .error(let msg) = state.updateStatus {
                Notice(icon: "exclamationmark.triangle.fill", color: .orange, text: msg)
            }
        }

        Card(title: "数据位置", icon: "externaldrive") {
            KV(key: "数据目录", value: AppPaths.supportDir.path)
            KV(key: "监控脚本", value: AppPaths.watchdogScript.path)
            KV(key: "仓库", value: "github.com/\(Updater.repo)")
            HStack {
                Spacer()
                Button("在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([AppPaths.supportDir])
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var updateControl: some View {
        switch state.updateStatus {
        case .checking, .downloading, .installing:
            ProgressView().controlSize(.small)
        case .available(let v, let url):
            Button("更新到 v\(v)") { state.downloadAndInstallUpdate(version: v, url: url) }
                .buttonStyle(HIGProminentButtonStyle())
                .disabled(Updater.isAppTranslocated())
        case .upToDate:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("已是最新").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("重新检查") { state.checkForUpdates() }.controlSize(.small)
            }
        default:
            Button("检查更新") { state.checkForUpdates() }
                .disabled(Updater.isAppTranslocated())
        }
    }
}
