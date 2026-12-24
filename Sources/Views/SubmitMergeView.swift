import SwiftUI
import AppKit

// MARK: - ⌘3 提交工具 · Release 合入 (P4 Merge) 子页签

private enum MergeCandidateFilter: String, CaseIterable, Identifiable, Hashable {
    case mine = "仅看我的"
    case all = "全部"
    case tapd = "含 TAPD 单号"
    var id: String { rawValue }
}

private enum MergeConflictStrategy: String, CaseIterable, Identifiable, Hashable {
    case amFallbackAt = "am_fallback_at"
    case forceAt = "force_at"
    var id: String { rawValue }

    var label: String {
        switch self {
        case .amFallbackAt: return "智能合并 -am，冲突取源 -at（推荐）"
        case .forceAt: return "全量覆盖源版本 -at"
        }
    }
}

struct SubmitMergeView: View {
    @EnvironmentObject var state: AppState
    let workspaceRoot: String
    let effectivePort: String?
    let effectiveUser: String?
    let mainClient: String?

    @State private var meta: MergeMetaResult? = nil
    @State private var loadingMeta: Bool = false
    @State private var lastMetaFetchedAt: Date? = nil

    @State private var sourceStream: String = "//xyy_project/dev"
    @State private var targetStream: String = ""
    @State private var targetClient: String = ""

    @State private var candidates: [MergeCandidateItem] = []
    @State private var loadingCandidates: Bool = false
    @State private var candidatesElapsedMs: Int = 0
    @State private var interchangesWarning: String = ""

    @State private var filterMode: MergeCandidateFilter = .mine
    @State private var searchText: String = ""
    @State private var allowNoTapd: Bool = false
    @State private var selectedCLs: Set<String> = []

    @State private var strategy: MergeConflictStrategy = .amFallbackAt
    @State private var excludeArtOnly: Bool = true

    @State private var preflight: MergePreflightResult? = nil
    @State private var loadingPreflight: Bool = false
    @State private var preflightIsForSubmit: Bool = false

    @State private var bannerError: String? = nil
    @State private var bannerInfo: String? = nil

    // 新建轻量 Release Workspace 弹窗
    @State private var showCreateClientSheet: Bool = false
    @State private var newClientName: String = ""
    @State private var newClientRoot: String = ""
    @State private var creatingClient: Bool = false
    @State private var createClientError: String? = nil

    // 提交二次确认
    @State private var showAutoSubmitConfirm: Bool = false

    private var matchingWorkspaces: [SubmitWorkspaceItem] {
        guard let meta else { return [] }
        let dst = targetStream.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mainLow = (mainClient ?? meta.main_client).lowercased()
        return meta.workspaces.filter { ws in
            ws.isLocal
                && ws.stream.lowercased() == dst
                && ws.name.lowercased() != mainLow
        }
    }

    private var selectedWorkspaceItem: SubmitWorkspaceItem? {
        meta?.workspaces.first { $0.name == targetClient }
    }

    private var orderedSelectedCLs: [String] {
        selectedCLs.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }
    }

    private var filteredCandidates: [MergeCandidateItem] {
        let kw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return candidates.filter { item in
            switch filterMode {
            case .mine:
                if !item.is_mine { return false }
            case .all:
                break
            case .tapd:
                if !item.has_tapd { return false }
            }
            if !kw.isEmpty {
                let hay = "\(item.cl) \(item.user) \(item.desc) \(item.tapd_tags.joined(separator: " "))".lowercased()
                if !hay.contains(kw) { return false }
            }
            return true
        }
    }

    private var selectableUnmergedCLs: [MergeCandidateItem] {
        filteredCandidates.filter { canSelect($0) }
    }

    private func canSelect(_ item: MergeCandidateItem) -> Bool {
        if item.merge_status == "merged" { return false }
        if !item.has_tapd && !allowNoTapd { return false }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            configBar
            Divider()

            if let err = bannerError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.red)
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.red)
                        .lineLimit(2)
                    Spacer()
                    Button("关闭") { bannerError = nil }.controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.red.opacity(0.08))
                Divider()
            } else if let msg = bannerInfo, !msg.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.green)
                    Text(msg)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.primary)
                        .lineLimit(2)
                    Spacer()
                    Button("关闭") { bannerInfo = nil }.controlSize(.mini)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.green.opacity(0.08))
                Divider()
            }

            HSplitView {
                candidatesPane
                    .frame(minWidth: 420, idealWidth: 520, maxWidth: .infinity)
                preflightAndRunPane
                    .frame(minWidth: 320, idealWidth: 390, maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            let stale = lastMetaFetchedAt.map { Date().timeIntervalSince($0) > 60 } ?? true
            if meta == nil || stale {
                loadMeta(forceRefreshCandidates: meta == nil)
            }
        }
        .sheet(isPresented: $showCreateClientSheet) {
            createClientSheet
        }
        .alert("确认合入并直接提交到 \(targetStreamShort)？", isPresented: $showAutoSubmitConfirm) {
            Button("确认合入并提交", role: .destructive) {
                runMerge(autoSubmit: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(
                "将严格按 CL 升序逐个合入 \(orderedSelectedCLs.count) 个 CL（\(orderedSelectedCLs.prefix(5).map { "#\($0)" }.joined(separator: ", "))\(orderedSelectedCLs.count > 5 ? "…" : "")）至 \(targetStream)。\n"
                + "使用独立 Workspace：\(targetClient)（不触碰主开发工作区）；策略：\(strategy.label)；描述自动附 [MERGE] 正式模板。"
            )
        }
    }

    private var targetStreamShort: String {
        targetStream.split(separator: "/").last.map(String.init) ?? targetStream
    }

    // MARK: - 顶部配置条（全 Picker 零手填）

    private var configBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                // 源 Stream
                HStack(spacing: 4) {
                    Text("源分支")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $sourceStream) {
                        if let list = meta?.source_streams, !list.isEmpty {
                            ForEach(list) { s in
                                Text(s.name).tag(s.stream)
                            }
                        } else {
                            Text("dev").tag("//xyy_project/dev")
                        }
                    }
                    .labelsHidden()
                    .frame(width: 118)
                    .controlSize(.small)
                    .onChange(of: sourceStream) { _, _ in
                        selectedCLs.removeAll()
                        preflight = nil
                        loadCandidates()
                    }
                }

                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)

                // 目标 Release Stream
                HStack(spacing: 4) {
                    Text("目标 Release")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Picker("", selection: $targetStream) {
                        if targetStream.isEmpty {
                            Text("（请选择）").tag("")
                        }
                        ForEach(meta?.target_streams ?? []) { s in
                            Text(s.name).tag(s.stream)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 176)
                    .controlSize(.small)
                    .onChange(of: targetStream) { _, _ in
                        autoSelectMatchingWorkspace()
                        selectedCLs.removeAll()
                        preflight = nil
                        loadCandidates()
                    }
                }

                // 合入 Workspace（仅展示目标 Stream + 本机 + 非主工作区）
                HStack(spacing: 4) {
                    Text("合入 Workspace")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    if matchingWorkspaces.isEmpty {
                        Button {
                            openCreateClientSheet()
                        } label: {
                            Label("新建轻量 Release 工作区", systemImage: "plus.circle.fill")
                                .font(.system(size: 11))
                        }
                        .controlSize(.small)
                        .buttonStyle(HIGProminentButtonStyle())
                        .disabled(targetStream.isEmpty || loadingMeta || state.submitLogStore.isRunning)
                    } else {
                        Picker("", selection: $targetClient) {
                            ForEach(matchingWorkspaces) { ws in
                                Text(ws.name).tag(ws.name)
                            }
                        }
                        .labelsHidden()
                        .frame(minWidth: 185, maxWidth: 250)
                        .controlSize(.small)
                        .onChange(of: targetClient) { _, _ in
                            preflight = nil
                            loadCandidates()
                        }

                        Button {
                            openCreateClientSheet()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11))
                        }
                        .controlSize(.small)
                        .help("新建轻量 Release 合入工作区（零全量 sync）")
                        .disabled(targetStream.isEmpty || state.submitLogStore.isRunning)
                    }
                }

                Spacer(minLength: 6)

                Button {
                    loadMeta(forceRefreshCandidates: true)
                } label: {
                    if loadingMeta || loadingCandidates {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                }
                .controlSize(.small)
                .disabled(loadingMeta || loadingCandidates || state.submitLogStore.isRunning)
            }

            // 隔离状态条（让用户一眼确认不会污染主工作区）
            HStack(spacing: 8) {
                if let ws = selectedWorkspaceItem {
                    Pill(text: "独立合入目录", color: .green)
                    Text(Theme.shortenPath(ws.root, keep: 3))
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                        .help(ws.root)
                } else if !targetStream.isEmpty {
                    Pill(text: "尚未创建本机轻量工作区（零 sync 秒建）", color: .orange)
                }
                Spacer()
                if candidatesElapsedMs > 0 {
                    Text("已加载 \(candidates.count) 条 · \(candidatesElapsedMs)ms")
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                }
                if !interchangesWarning.isEmpty {
                    Pill(text: "合入状态查询降级", color: .orange)
                        .help(interchangesWarning)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.headerBackground)
    }

    // MARK: - 左侧：源分支已提交 CL 列表

    private var candidatesPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HIGSegmentBar(
                    items: MergeCandidateFilter.allCases,
                    selection: $filterMode,
                    title: { $0.rawValue }
                )
                .onChange(of: filterMode) { _, newMode in
                    // 切到「全部」或「仅看我的」重新按服务端 filter 拉一次，避免遗漏本人较早 CL
                    if newMode == .mine || newMode == .all {
                        loadCandidates()
                    }
                }

                TextField("搜索 CL / 作者 / 单号 / 描述…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(minWidth: 120)

                Spacer(minLength: 4)

                Button("全选未合入") {
                    for item in selectableUnmergedCLs where item.merge_status == "unmerged" {
                        selectedCLs.insert(item.cl)
                    }
                    preflight = nil
                }
                .controlSize(.mini)
                .disabled(selectableUnmergedCLs.isEmpty)

                Button("清空") {
                    selectedCLs.removeAll()
                    preflight = nil
                }
                .controlSize(.mini)
                .disabled(selectedCLs.isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            HStack(spacing: 10) {
                Toggle("允许无 TAPD 单号合入", isOn: $allowNoTapd)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .onChange(of: allowNoTapd) { _, allowed in
                        if !allowed {
                            let noTapd = Set(candidates.filter { !$0.has_tapd }.map(\.cl))
                            selectedCLs.subtract(noTapd)
                        }
                        preflight = nil
                    }
                Spacer()
                Text("已选 \(selectedCLs.count) 个（按 CL 升序执行）")
                    .font(.system(size: 10.5))
                    .foregroundStyle(selectedCLs.isEmpty ? Color.secondary : Color.accentColor)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)

            Divider()

            if loadingCandidates && candidates.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在拉取 \(sourceStream) 已提交 CL 与合入状态…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredCandidates.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                    Text(candidates.isEmpty ? "暂无可展示的源分支 CL" : "当前筛选条件下无匹配 CL")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredCandidates) { item in
                    candidateRow(item)
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
    }

    @ViewBuilder
    private func candidateRow(_ item: MergeCandidateItem) -> some View {
        let checked = selectedCLs.contains(item.cl)
        let allowed = canSelect(item)

        HStack(alignment: .top, spacing: 8) {
            Button {
                guard allowed else { return }
                if checked {
                    selectedCLs.remove(item.cl)
                } else {
                    selectedCLs.insert(item.cl)
                }
                preflight = nil
            } label: {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 13))
                    .foregroundStyle(checked ? Color.accentColor : (allowed ? Color.secondary : Color.secondary.opacity(0.35)))
            }
            .buttonStyle(.plain)
            .disabled(!allowed || state.submitLogStore.isRunning)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("CL \(item.cl)")
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    Text(item.user)
                        .font(.system(size: 10.5, weight: item.is_mine ? .semibold : .regular))
                        .foregroundStyle(item.is_mine ? Color.blue : Color.secondary)
                    if !item.date_str.isEmpty {
                        Text(item.date_str)
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if item.has_tapd, let firstTag = item.tapd_tags.first {
                        Pill(text: firstTag, color: .blue)
                    } else {
                        Pill(text: "缺 TAPD 单号", color: .red)
                    }

                    statusBadge(item)
                }

                Text(item.short_desc)
                    .font(.system(size: 11))
                    .foregroundStyle(item.merge_status == "merged" ? .secondary : .primary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            guard allowed && !state.submitLogStore.isRunning else { return }
            if checked { selectedCLs.remove(item.cl) } else { selectedCLs.insert(item.cl) }
            preflight = nil
        }
        .opacity(item.merge_status == "merged" ? 0.68 : 1.0)
    }

    @ViewBuilder
    private func statusBadge(_ item: MergeCandidateItem) -> some View {
        switch item.merge_status {
        case "merged":
            Pill(text: "已合入", color: .green)
        case "pending":
            Pill(text: "待提交 #\(item.pending_cl)", color: .blue)
        case "unmerged":
            Pill(text: "未合入", color: .secondary)
        default:
            Pill(text: "状态未知", color: .orange)
        }
    }

    // MARK: - 右侧：预检与执行操作区

    private var preflightAndRunPane: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // 选中队列与策略配置
                    Card(title: "合入策略与选中队列", icon: "arrow.triangle.merge") {
                        if !orderedSelectedCLs.isEmpty {
                            Pill(text: "\(orderedSelectedCLs.count) CL（升序）", color: .blue)
                        }
                    } content: {
                        if orderedSelectedCLs.isEmpty {
                            Text("在左侧勾选需要合入的源 CL（系统自动按 CL 号升序排队）。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        } else {
                            Text(orderedSelectedCLs.map { "#\($0)" }.joined(separator: "  →  "))
                                .font(Theme.mono)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                        }

                        Divider()

                        HStack(spacing: 8) {
                            Text("冲突策略")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Picker("", selection: $strategy) {
                                ForEach(MergeConflictStrategy.allCases) { st in
                                    Text(st.label).tag(st)
                                }
                            }
                            .labelsHidden()
                            .controlSize(.small)
                        }

                        HStack(spacing: 12) {
                            Toggle("自动排除 ArtOnly 目录", isOn: $excludeArtOnly)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 11))
                                .onChange(of: excludeArtOnly) { _, _ in preflight = nil }

                            Spacer()

                            Button {
                                runPreflight(forSubmit: false)
                            } label: {
                                if loadingPreflight {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("预检选中 CL", systemImage: "checkmark.shield")
                                        .font(.system(size: 11))
                                }
                            }
                            .controlSize(.small)
                            .disabled(orderedSelectedCLs.isEmpty || targetClient.isEmpty || loadingPreflight || state.submitLogStore.isRunning)
                        }
                    }

                    // 预检结果卡片
                    if let pre = preflight {
                        preflightResultCard(pre)
                    }
                }
                .padding(10)
            }

            Divider()

            // 底部双按钮区（Pending 主动作 + 直接提交次动作）
            VStack(alignment: .leading, spacing: 6) {
                let blocked = (preflight != nil && preflight?.can_proceed == false && !preflightIsForSubmit)
                let disabledBase = orderedSelectedCLs.isEmpty || targetClient.isEmpty || state.submitLogStore.isRunning || loadingPreflight

                HStack(spacing: 8) {
                    Button {
                        runMerge(autoSubmit: false)
                    } label: {
                        Label("仅合至 Pending CL（推荐先核对）", systemImage: "tray.and.arrow.down.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .controlSize(.regular)
                    .buttonStyle(HIGProminentButtonStyle())
                    .disabled(disabledBase || blocked)

                    Button {
                        prepareAutoSubmit()
                    } label: {
                        Label("合入并直接提交", systemImage: "paperplane.fill")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .controlSize(.regular)
                    .disabled(disabledBase)
                }

                Text("合入仅作用于独立 Release Workspace（零全量 sync），不触碰主开发工作区；行为树 .asset 将在合入后自动校验单行 JSON。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(Theme.headerBackground)
        }
    }

    @ViewBuilder
    private func preflightResultCard(_ pre: MergePreflightResult) -> some View {
        Card(
            title: "预检结果",
            icon: pre.can_proceed ? "checkmark.seal.fill" : "xmark.octagon.fill"
        ) {
            HStack(spacing: 5) {
                if pre.excluded_art_only_count > 0 {
                    Pill(text: "已剔除 ArtOnly \(pre.excluded_art_only_count)", color: .secondary)
                }
                Pill(text: pre.can_proceed ? "预检通过" : "存在阻断项", color: pre.can_proceed ? .green : .red)
            }
        } content: {
            ForEach(pre.blocking_errors, id: \.self) { err in
                Notice(icon: "xmark.octagon.fill", color: .red, text: err)
            }
            ForEach(pre.warnings, id: \.self) { warn in
                Notice(icon: "exclamationmark.triangle.fill", color: .orange, text: warn)
            }

            ForEach(pre.cl_reports) { rep in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("CL \(rep.cl)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        Text("原提交人 \(rep.user)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(rep.files.count) 文件")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                    }

                    Text(rep.preview_merge_desc)
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.wellBackground))

                    ForEach(rep.files.prefix(25)) { f in
                        HStack(spacing: 5) {
                            Text(f.action)
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(f.action.contains("delete") ? Color.red : (f.action.contains("add") ? Color.green : Color.blue))
                                .frame(width: 44, alignment: .leading)
                            Text(f.relPath)
                                .font(Theme.monoSmall)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(f.depotFile)
                            Spacer()
                            if f.alreadyIntegrated {
                                Pill(text: "已合", color: .green)
                            }
                            if f.binaryPiggybackRisk {
                                Pill(text: "二进制搭车", color: .red)
                                    .help(f.gapNote)
                            } else if f.hasIntermediateGap {
                                Pill(text: "缺中间版", color: .orange)
                                    .help(f.gapNote)
                            }
                            if f.isBtAsset {
                                Pill(text: "BT JSON", color: .purple)
                            }
                            if f.isOverlap {
                                Pill(text: "多CL重叠", color: .orange)
                            }
                        }
                    }
                    if rep.files.count > 25 {
                        Text("… 其余 \(rep.files.count - 25) 个文件已折叠")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 4)
                if rep.id != pre.cl_reports.last?.id {
                    Divider()
                }
            }
        }
    }

    // MARK: - 新建轻量 Release Workspace 弹窗

    private var createClientSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("新建轻量 Release 合入工作区")
                .font(.system(size: 15, weight: .semibold))
            Text("仅创建 P4 Client 映射与空目录，零全量 sync、绝不触碰主开发工作区。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Text("目标 Stream")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 84, alignment: .leading)
                Text(targetStream)
                    .font(Theme.mono)
            }

            HStack(spacing: 8) {
                Text("Workspace 名")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 84, alignment: .leading)
                TextField("ryan_Mac_release_xxx_merge", text: $newClientName)
                    .font(Theme.mono)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: 8) {
                Text("本地目录")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(width: 84, alignment: .leading)
                TextField("/Users/.../WorkSpace/XYY_Merge_...", text: $newClientRoot)
                    .font(Theme.mono)
                    .textFieldStyle(.roundedBorder)
                Button("选择…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = true
                    if !newClientRoot.isEmpty {
                        panel.directoryURL = URL(fileURLWithPath: newClientRoot).deletingLastPathComponent()
                    }
                    if panel.runModal() == .OK, let url = panel.url {
                        newClientRoot = url.path
                    }
                }
                .controlSize(.small)
            }

            if let err = createClientError, !err.isEmpty {
                Notice(icon: "xmark.octagon.fill", color: .red, text: err)
            }

            HStack {
                Spacer()
                Button("取消") { showCreateClientSheet = false }
                    .disabled(creatingClient)
                Button(creatingClient ? "创建中…" : "创建轻量工作区") {
                    submitCreateClient()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(creatingClient || newClientName.trimmingCharacters(in: .whitespaces).isEmpty || newClientRoot.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    // MARK: - 动作桥接

    private func openCreateClientSheet() {
        let user = (meta?.p4user.isEmpty == false ? meta!.p4user : (effectiveUser ?? "mac"))
        let short = targetStreamShort
        let safeShort = short.replacingOccurrences(of: "[^A-Za-z0-9_.-]", with: "_", options: .regularExpression)
        let parent = (meta?.default_merge_parent_dir.isEmpty == false)
            ? meta!.default_merge_parent_dir
            : (NSHomeDirectory() + "/WorkSpace")
        newClientName = "\(user)_Mac_\(safeShort)_merge"
        newClientRoot = (parent as NSString).appendingPathComponent("XYY_Merge_\(safeShort)")
        createClientError = nil
        showCreateClientSheet = true
    }

    private func autoSelectMatchingWorkspace() {
        let matches = matchingWorkspaces
        if matches.contains(where: { $0.name == targetClient }) { return }
        targetClient = matches.first?.name ?? ""
    }

    private func loadMeta(forceRefreshCandidates: Bool) {
        loadingMeta = true
        bannerError = nil
        Task {
            do {
                let res = try await state.submitBridge.runJSON(
                    MergeMetaResult.self,
                    workspace: workspaceRoot,
                    port: effectivePort,
                    user: effectiveUser,
                    client: mainClient,
                    subcommandArgs: ["merge-meta", "--json"]
                )
                self.meta = res
                self.lastMetaFetchedAt = Date()
                if self.sourceStream.isEmpty || !res.source_streams.contains(where: { $0.stream == self.sourceStream }) {
                    self.sourceStream = res.source_streams.first?.stream ?? "//xyy_project/dev"
                }
                if self.targetStream.isEmpty || !res.target_streams.contains(where: { $0.stream == self.targetStream }) {
                    // 优先默认选中本机已建好轻量工作区的 Release Stream，否则选最新 Release Stream
                    let localRelStream = res.workspaces.first(where: { $0.isLocal && $0.stream.contains("/release_") })?.stream
                    self.targetStream = localRelStream ?? res.target_streams.first?.stream ?? ""
                }
                self.autoSelectMatchingWorkspace()
                self.loadingMeta = false
                if forceRefreshCandidates && !self.targetStream.isEmpty {
                    self.loadCandidates()
                }
            } catch {
                self.loadingMeta = false
                self.bannerError = "加载 Release Stream / Workspace 元信息失败：\(error.localizedDescription)"
            }
        }
    }

    private func loadCandidates() {
        guard !targetStream.isEmpty else { return }
        loadingCandidates = true
        bannerError = nil
        interchangesWarning = ""
        let src = sourceStream
        let dst = targetStream
        let tClient = targetClient
        let authorArg: String = (filterMode == .mine) ? (meta?.p4user ?? effectiveUser ?? "") : ""
        Task {
            do {
                var sub = ["merge-candidates", "--source-stream", src, "--target-stream", dst, "--limit", "50", "--json"]
                if !tClient.isEmpty { sub.append(contentsOf: ["--target-client", tClient]) }
                if !authorArg.isEmpty { sub.append(contentsOf: ["--author", authorArg]) }
                let res = try await state.submitBridge.runJSON(
                    MergeCandidatesResult.self,
                    workspace: workspaceRoot,
                    port: effectivePort,
                    user: effectiveUser,
                    client: mainClient,
                    subcommandArgs: sub
                )
                self.candidates = res.items
                self.candidatesElapsedMs = res.elapsed_ms
                self.interchangesWarning = res.interchanges_ok ? "" : res.interchanges_error
                // 移除已合入项的残留勾选
                let mergedSet = Set(res.items.filter { $0.merge_status == "merged" }.map(\.cl))
                self.selectedCLs.subtract(mergedSet)
                self.loadingCandidates = false
            } catch {
                self.loadingCandidates = false
                self.bannerError = "拉取源分支 CL 列表失败：\(error.localizedDescription)"
            }
        }
    }

    private func submitCreateClient() {
        creatingClient = true
        createClientError = nil
        let dst = targetStream
        let cname = newClientName.trimmingCharacters(in: .whitespacesAndNewlines)
        let croot = newClientRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let res = try await state.submitBridge.runJSON(
                    MergeCreateClientResult.self,
                    workspace: workspaceRoot,
                    port: effectivePort,
                    user: effectiveUser,
                    client: mainClient,
                    subcommandArgs: [
                        "merge-create-client",
                        "--target-stream", dst,
                        "--client-name", cname,
                        "--root-dir", croot,
                        "--json",
                    ]
                )
                self.creatingClient = false
                if res.success, let created = res.client {
                    self.showCreateClientSheet = false
                    self.targetClient = created.name
                    self.bannerInfo = res.message ?? "已创建轻量工作区 \(created.name)"
                    self.loadMeta(forceRefreshCandidates: true)
                    self.state.refreshP4Clients(force: true)
                } else {
                    self.createClientError = res.error ?? "创建失败"
                }
            } catch {
                self.creatingClient = false
                self.createClientError = error.localizedDescription
            }
        }
    }

    private func runPreflight(forSubmit: Bool, onComplete: ((MergePreflightResult) -> Void)? = nil) {
        guard !orderedSelectedCLs.isEmpty, !targetClient.isEmpty else { return }
        loadingPreflight = true
        bannerError = nil
        preflightIsForSubmit = forSubmit
        let cls = orderedSelectedCLs
        let src = sourceStream
        let dst = targetStream
        let tClient = targetClient
        let incArt = !excludeArtOnly
        let allowNT = allowNoTapd
        Task {
            do {
                let tmp = try SubmitBridge.writeTempJSON(cls)
                var sub = [
                    "merge-preflight",
                    "--source-stream", src,
                    "--target-stream", dst,
                    "--target-client", tClient,
                    "--cls-json", tmp,
                    "--mode", forSubmit ? "submit" : "pending",
                    "--json",
                ]
                if incArt { sub.append("--include-art-only") }
                if allowNT { sub.append("--allow-no-tapd") }
                let res = try await state.submitBridge.runJSON(
                    MergePreflightResult.self,
                    workspace: workspaceRoot,
                    port: effectivePort,
                    user: effectiveUser,
                    client: mainClient,
                    subcommandArgs: sub
                )
                self.preflight = res
                self.loadingPreflight = false
                onComplete?(res)
            } catch {
                self.loadingPreflight = false
                self.bannerError = "预检失败：\(error.localizedDescription)"
            }
        }
    }

    private func prepareAutoSubmit() {
        runPreflight(forSubmit: true) { res in
            if res.can_proceed {
                self.showAutoSubmitConfirm = true
            }
        }
    }

    private func runMerge(autoSubmit: Bool) {
        guard !orderedSelectedCLs.isEmpty, !targetClient.isEmpty else { return }
        let cls = orderedSelectedCLs
        let src = sourceStream
        let dst = targetStream
        let tClient = targetClient
        let strat = strategy.rawValue
        let incArt = !excludeArtOnly
        let allowNT = allowNoTapd
        bannerError = nil
        bannerInfo = nil

        let label = autoSubmit ? "Release 合入并提交" : "Release 合入至 Pending CL"
        state.submitLogStore.beginRun(initialMessage: "[\(label)] \(src) -> \(dst)（\(cls.count) 个 CL，Workspace: \(tClient)）")

        Task {
            do {
                let tmp = try SubmitBridge.writeTempJSON(cls)
                var sub = [
                    "merge-run",
                    "--source-stream", src,
                    "--target-stream", dst,
                    "--target-client", tClient,
                    "--cls-json", tmp,
                    "--strategy", strat,
                    "--stream",
                ]
                if autoSubmit {
                    sub.append("--auto-submit")
                } else {
                    sub.append("--pending-only")
                }
                if incArt { sub.append("--include-art-only") }
                if allowNT { sub.append("--allow-no-tapd") }

                let code = await state.submitBridge.runStream(
                    workspace: workspaceRoot,
                    port: effectivePort,
                    user: effectiveUser,
                    client: mainClient,
                    subcommandArgs: sub,
                    store: state.submitLogStore
                )
                if code == 0 {
                    self.selectedCLs.removeAll()
                    self.preflight = nil
                    self.bannerInfo = state.submitLogStore.lastMessage ?? "Release 合入完成"
                }
                self.loadCandidates()
            } catch {
                state.submitLogStore.appendLog(level: "FAIL", message: error.localizedDescription)
                state.submitLogStore.finishUnexpected(exitCode: 1, fallbackMessage: error.localizedDescription)
            }
        }
    }
}
