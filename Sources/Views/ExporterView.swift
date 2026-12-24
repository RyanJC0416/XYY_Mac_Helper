import SwiftUI
import AppKit

private enum ExporterFilterMode: String, CaseIterable, Identifiable, Hashable {
    case all = "全部"
    case checkedOut = "已 Checkout"
    var id: String { rawValue }
}

struct ExporterView: View {
    @EnvironmentObject var state: AppState
    @State private var filterMode: ExporterFilterMode = .all
    @State private var expandedCategories: Set<String> = []
    @State private var expandedWorkbooks: Set<String> = []
    @State private var hasAutoExpandedCheckedOut: Bool = false
    @State private var ignoreStale: Bool = false
    @State private var showLogPane: Bool = true

    private var searchText: String { state.exporterSearchText }

    private var allWorkbooks: [ExporterWorkbook] {
        state.exporterScan?.workbooks ?? []
    }

    private var checkedOutAll: [ExporterWorkbook] {
        allWorkbooks.filter(\.checked_out)
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredWorkbooks: [ExporterWorkbook] {
        let base = filterMode == .checkedOut ? checkedOutAll : allWorkbooks
        let raw = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !raw.isEmpty else { return base }
        let tokens = raw.components(separatedBy: CharacterSet(charactersIn: " _/\\")).filter { !$0.isEmpty }
        func matches(_ text: String) -> Bool {
            let low = text.lowercased()
            return tokens.allSatisfy { low.contains($0) }
        }
        return base.filter { wb in
            matches(wb.name)
                || matches(wb.category)
                || matches(wb.rel_path)
                || wb.sheets.contains { matches($0.sheet_name) || matches($0.table_name) }
        }
    }

    private var checkedOutFiltered: [ExporterWorkbook] {
        filteredWorkbooks.filter(\.checked_out)
    }

    private var categorizedFiltered: [(category: String, items: [ExporterWorkbook])] {
        var map: [String: [ExporterWorkbook]] = [:]
        for wb in filteredWorkbooks {
            let cat = wb.category.isEmpty ? "." : wb.category
            map[cat, default: []].append(wb)
        }
        return map.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { (category: $0, items: map[$0] ?? []) }
    }

    private var selectedWorkbookCount: Int {
        var paths = Set<String>()
        for key in state.exporterSelectedSheetKeys {
            if let sep = key.range(of: "||") {
                paths.insert(String(key[..<sep.lowerBound]))
            }
        }
        return paths.count
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar
            VSplitView {
                VStack(spacing: 0) {
                    searchFilterBar
                    Divider()
                    tableListArea
                }
                .frame(minHeight: 180, maxHeight: .infinity)

                if showLogPane {
                    ExporterLogPane(
                        store: state.exporterLogStore,
                        isBusy: state.exporterRunning || state.binToolsServiceState == .building,
                        checkedOutCL: state.exporterLastResult?.checked_out_cl
                    )
                    .frame(minHeight: 140, idealHeight: 215, maxHeight: .infinity)
                }
            }
            bottomActionBar
        }
        .background(Theme.canvasBackground)
        .onAppear {
            if state.exporterScan == nil && !state.exporterScanning {
                state.refreshExporterScan()
            } else {
                autoExpandCheckedOutIfNeeded()
            }
        }
        .onChange(of: state.exporterScan?.workbooks.count ?? 0) { _, _ in
            autoExpandCheckedOutIfNeeded()
        }
    }

    private func autoExpandCheckedOutIfNeeded() {
        guard !hasAutoExpandedCheckedOut else { return }
        let co = checkedOutAll
        if !co.isEmpty {
            for wb in co {
                expandedWorkbooks.insert(wb.path)
            }
            hasAutoExpandedCheckedOut = true
        }
    }

    // MARK: - 顶栏（统一 HIGPageHeader）

    private var topHeaderBar: some View {
        HIGPageHeader(
            title: "导表工具",
            subtitle: "大表 → 零公式小表 + data.bytes（严格同 CL 提交校验）",
            icon: "tablecells",
            iconColor: .green
        ) {
            HStack(spacing: 10) {
                if let bf = state.exporterScan?.bin_files["data.bytes"] {
                    let mb = String(format: "%.2f MB", Double(bf.size) / 1048576.0)
                    Text(bf.exists ? "data.bytes \(mb) · \(bf.mtime)" : "data.bytes 未生成")
                        .font(Theme.monoSmall)
                        .foregroundStyle(bf.touched == true ? Color.green : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Theme.wellBackground))
                        .fixedSize()
                }

                HStack(spacing: 5) {
                    Toggle("BinTools 监听", isOn: Binding(
                        get: { state.binToolsServiceState.isActive },
                        set: { $0 ? state.startBinToolsService() : state.stopBinToolsService() }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(.green)

                    if state.binToolsServiceState.isActive {
                        Pill(text: state.binToolsServiceState.label, color: .green)
                    }
                }
                .fixedSize()

                Button {
                    hasAutoExpandedCheckedOut = false
                    state.refreshExporterScan()
                } label: {
                    if state.exporterScanning {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                }
                .controlSize(.small)
                .fixedSize()
                .disabled(state.exporterScanning || state.exporterRunning)
            }
        }
    }

    // MARK: - 搜索与筛选条

    private var searchFilterBar: some View {
        VStack(spacing: 7) {
            HStack(spacing: 10) {
                HIGSearchField(
                    prompt: "搜索大表名 / 大类 / Sheet / Res 表名…（共 \(allWorkbooks.count) 本）",
                    text: $state.exporterSearchText
                )
                .frame(minWidth: 180, maxWidth: .infinity)

                HIGSegmentBar(
                    items: ExporterFilterMode.allCases,
                    selection: $filterMode,
                    title: { $0.rawValue },
                    badge: { mode in mode == .all ? allWorkbooks.count : checkedOutAll.count }
                )

                HStack(spacing: 2) {
                    MiniButton(icon: "rectangle.expand.vertical", help: "全部展开大类") {
                        for g in categorizedFiltered { expandedCategories.insert(g.category) }
                    }
                    MiniButton(icon: "rectangle.compress.vertical", help: "全部折叠大类") {
                        expandedCategories.removeAll()
                    }
                }
            }

            if !state.exporterSelectedSheetKeys.isEmpty || (state.exporterError?.isEmpty == false) {
                HStack(spacing: 10) {
                    if !state.exporterSelectedSheetKeys.isEmpty {
                        Label("已选 \(selectedWorkbookCount) 本大表 · \(state.exporterSelectedSheetKeys.count) 个 Sheet", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                        Button("清空选择") {
                            state.exporterSelectedSheetKeys.removeAll()
                        }
                        .font(.system(size: 11))
                        .buttonStyle(HIGIconButtonStyle())
                    }
                    Spacer()
                    if let err = state.exporterError, !err.isEmpty {
                        Text(err)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        .padding(.horizontal, Theme.Metric.windowPad)
        .padding(.vertical, 9)
    }

    // MARK: - 主选表树（已 Checkout 置顶 + 可折叠大类）

    private var tableListArea: some View {
        Group {
            if state.exporterScanning && allWorkbooks.isEmpty {
                HIGEmptyState(
                    icon: "doc.text.magnifyingglass",
                    title: "正在扫描配置大表",
                    caption: "正在读取 original_excel 与 Perforce checkout 状态…"
                ) {
                    ProgressView().controlSize(.small)
                }
            } else if filteredWorkbooks.isEmpty {
                HIGEmptyState(
                    icon: "tablecells.badge.ellipsis",
                    title: filterMode == .checkedOut ? "暂无已 Checkout 的大表" : "未找到匹配的表格",
                    caption: filterMode == .checkedOut ? "可先在 P4 中 checkout 大表，或切换「全部」浏览全部 \(allWorkbooks.count) 本表格。" : "请尝试调整搜索关键词。"
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if !checkedOutFiltered.isEmpty {
                            checkedOutPinnedSection
                        }

                        ForEach(categorizedFiltered, id: \.category) { group in
                            categorySectionView(category: group.category, items: group.items)
                        }
                    }
                    .padding(Theme.Metric.windowPad)
                }
            }
        }
    }

    @ViewBuilder
    private func categorySectionView(category: String, items: [ExporterWorkbook]) -> some View {
        let isOpen = isSearching || expandedCategories.contains(category)
        let coCount = items.filter(\.checked_out).count
        let selectedInCat = items.reduce(0) { acc, wb in
            acc + wb.sheets.filter { state.exporterSelectedSheetKeys.contains("\(wb.path)||\($0.sheet_name)") }.count
        }

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                Text(category)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("\(items.count) 本大表")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)

                if coCount > 0 {
                    Text("\(coCount) 已 Checkout")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                }

                if selectedInCat > 0 {
                    Text("已选 \(selectedInCat) sheet")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                }

                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .higHoverRow()
            .onTapGesture {
                if expandedCategories.contains(category) {
                    expandedCategories.remove(category)
                } else {
                    expandedCategories.insert(category)
                }
            }

            if isOpen {
                Divider()
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, wb in
                    if idx > 0 { Divider() }
                    workbookRowView(wb, highlightStyle: false)
                }
            }
        }
        .background(Theme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                .strokeBorder(Theme.border, lineWidth: 1)
        )
    }

    private var checkedOutPinnedSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "star.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text("已 Checkout 的大表（P4）")
                    .font(.system(size: 12, weight: .semibold))
                Text("改完大表 checkout 后自动置顶，已展开 Sheet")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("全选这些表") {
                    for wb in checkedOutFiltered {
                        expandedWorkbooks.insert(wb.path)
                        for sh in wb.sheets {
                            state.exporterSelectedSheetKeys.insert("\(wb.path)||\(sh.sheet_name)")
                        }
                    }
                }
                .controlSize(.mini)
            }

            VStack(spacing: 0) {
                ForEach(Array(checkedOutFiltered.enumerated()), id: \.element.id) { idx, wb in
                    if idx > 0 { Divider() }
                    workbookRowView(wb, highlightStyle: true)
                }
            }
            .background(Color.accentColor.opacity(0.05))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private func workbookRowView(_ wb: ExporterWorkbook, highlightStyle: Bool) -> some View {
        let keys = wb.sheets.map { "\(wb.path)||\($0.sheet_name)" }
        let selectedCount = keys.filter { state.exporterSelectedSheetKeys.contains($0) }.count
        let allSelected = !keys.isEmpty && selectedCount == keys.count
        let isExpanded = expandedWorkbooks.contains(wb.path) || selectedCount > 0

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    toggleWorkbook(wb, allSelected: allSelected)
                } label: {
                    Image(systemName: allSelected ? "checkmark.square.fill" : (selectedCount > 0 ? "minus.square.fill" : "square"))
                        .font(.system(size: 14))
                        .foregroundStyle(selectedCount > 0 ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(HIGIconButtonStyle())

                Button {
                    toggleWorkbook(wb, allSelected: allSelected)
                } label: {
                    HStack(spacing: 6) {
                        Text(wb.name)
                            .font(.system(size: 12, weight: wb.checked_out ? .semibold : .regular))
                            .foregroundStyle(.primary)
                        if highlightStyle && !wb.category.isEmpty {
                            Text(wb.category)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if wb.checked_out {
                    Text(wb.checked_out_cl.isEmpty ? "已 Checkout" : "已 Checkout · CL \(wb.checked_out_cl)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.14)))
                }

                Button {
                    if expandedWorkbooks.contains(wb.path) {
                        expandedWorkbooks.remove(wb.path)
                    } else {
                        expandedWorkbooks.insert(wb.path)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("\(wb.sheets.count) sheets")
                            .font(.system(size: 11))
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Theme.wellBackground))
                }
                .buttonStyle(HIGIconButtonStyle())
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .higHoverRow()

            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(wb.sheets) { sh in
                        let k = "\(wb.path)||\(sh.sheet_name)"
                        let checked = state.exporterSelectedSheetKeys.contains(k)
                        HStack(spacing: 8) {
                            Image(systemName: checked ? "checkmark.square.fill" : "square")
                                .font(.system(size: 13))
                                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                            Text(sh.sheet_name)
                                .font(.system(size: 12))
                            Text(sh.table_name)
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(RoundedRectangle(cornerRadius: 4).fill(Theme.wellBackground))
                            Spacer()
                            Text(sh.small_exists ? "更新小表" : "新建小表")
                                .font(.system(size: 10))
                                .foregroundStyle(sh.small_exists ? Color.secondary : Color.blue)
                        }
                        .padding(.leading, 32)
                        .padding(.trailing, 12)
                        .padding(.vertical, 5)
                        .higHoverRow(selected: checked, paintSelected: true)
                        .onTapGesture {
                            if checked {
                                state.exporterSelectedSheetKeys.remove(k)
                            } else {
                                state.exporterSelectedSheetKeys.insert(k)
                            }
                        }
                    }
                }
                .padding(.bottom, 5)
                .background(Theme.wellBackground.opacity(0.45))
            }
        }
    }

    private func toggleWorkbook(_ wb: ExporterWorkbook, allSelected: Bool) {
        let keys = wb.sheets.map { "\(wb.path)||\($0.sheet_name)" }
        if allSelected {
            for k in keys { state.exporterSelectedSheetKeys.remove(k) }
            expandedWorkbooks.remove(wb.path)
        } else {
            for k in keys { state.exporterSelectedSheetKeys.insert(k) }
            expandedWorkbooks.insert(wb.path)
        }
    }

    // MARK: - 底部操作栏（统一 HIGActionFooter）

    private var bottomActionBar: some View {
        HIGActionFooter {
            HStack(spacing: 6) {
                Text("目标 CL:")
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $state.exporterCheckoutTarget) {
                    Text("自动跟随大表 CL（无则新建）").tag("auto")
                    ForEach(state.exporterScan?.pending_cls ?? []) { item in
                        Text("CL \(item.cl) · \(item.shortDesc)").tag(item.cl)
                    }
                    Text("新建 Pending CL").tag("new")
                }
                .labelsHidden()
                .frame(width: 190)
                .controlSize(.small)
            }

            Toggle("忽略过期", isOn: $ignoreStale)
                .toggleStyle(.checkbox)
                .font(Theme.TypeStyle.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
                .help("不建议：跳过铁律 #9 过期检查")

            Spacer()

            Button {
                showLogPane.toggle()
            } label: {
                Image(systemName: showLogPane ? "terminal.fill" : "terminal")
                    .font(.system(size: 12))
            }
            .controlSize(.regular)
            .help(showLogPane ? "收起运行日志" : "展开运行日志")

            Button(state.binToolsServiceState.isActive ? "增量构建" : "仅跑 BinTools") {
                if state.binToolsServiceState.isActive {
                    state.triggerBinToolsServiceRun()
                } else {
                    state.runBinToolsOnly()
                }
            }
            .controlSize(.regular)
            .fixedSize()
            .disabled(state.exporterRunning || state.binToolsServiceState == .building)

            Button("仅导出") {
                state.runExporterForSelectedSheets(
                    checkoutCL: nil,
                    clDesc: state.exporterCLDesc,
                    ignoreStale: ignoreStale
                )
            }
            .controlSize(.regular)
            .fixedSize()
            .disabled(state.exporterRunning || state.exporterSelectedSheetKeys.isEmpty)

            Button {
                state.runExporterForSelectedSheets(
                    checkoutCL: state.exporterCheckoutTarget,
                    clDesc: state.exporterCLDesc,
                    ignoreStale: ignoreStale
                )
            } label: {
                Label(state.exporterRunning ? "导表中…" : "导出并 Checkout", systemImage: "play.fill")
            }
            .buttonStyle(HIGProminentButtonStyle())
            .controlSize(.regular)
            .fixedSize()
            .disabled(state.exporterRunning || state.exporterSelectedSheetKeys.isEmpty)
        }
    }
}

// MARK: - 独立日志与诊断面板（仅订阅 ExporterLogStore，零影响大表树与主窗口性能）

private struct ExporterLogPane: View {
    @ObservedObject var store: ExporterLogStore
    let isBusy: Bool
    let checkedOutCL: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Text(isBusy ? "运行诊断与实时日志（正在执行…）" : "运行诊断与实时日志（拖拽上方分隔线可自由拉伸）")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let cl = checkedOutCL {
                    Text("已检出至 CL \(cl)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.green)
                        .fixedSize()
                }
                Spacer(minLength: 6)
                if !store.diagnostics.isEmpty {
                    Text("\(store.diagnostics.count) 项报错/提示")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(store.diagnostics.contains(where: \.isError) ? Color.red : Color.orange)
                        .fixedSize()
                    Button("复制诊断") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(store.diagnostics.map(\.formattedLine).joined(separator: "\n"), forType: .string)
                    }
                    .controlSize(.mini)
                    .fixedSize()
                }
                Button("清空日志") {
                    store.clear()
                }
                .controlSize(.mini)
                .fixedSize()
            }

            if !store.diagnostics.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(store.diagnostics) { item in
                            HStack(alignment: .top, spacing: 6) {
                                Text(item.category)
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(item.isError ? Color.red : Color.orange)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill((item.isError ? Color.red : Color.orange).opacity(0.12)))

                                VStack(alignment: .leading, spacing: 1) {
                                    if !item.tableName.isEmpty {
                                        Text(item.tableName)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(item.isError ? Color.red : Color.primary)
                                            .textSelection(.enabled)
                                    }
                                    if !item.detail.isEmpty {
                                        Text(item.detail)
                                            .font(Theme.monoSmall)
                                            .foregroundStyle(item.isError ? Color.red.opacity(0.92) : Color.orange)
                                            .textSelection(.enabled)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(6)
                }
                .frame(minHeight: 54, maxHeight: 140)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        if store.logs.isEmpty {
                            Text("（等待导出或 BinTools 服务日志… 可拖拽上方分隔线调整高度）")
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(store.logs.enumerated()), id: \.offset) { idx, line in
                                let isAgentLine = line.contains("[Agent]")
                                HStack(alignment: .firstTextBaseline, spacing: 5) {
                                    if isAgentLine {
                                        Text("Agent")
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Color.indigo)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.indigo.opacity(0.14)))
                                    }
                                    Text(isAgentLine ? line.replacingOccurrences(of: "[Agent] ", with: "") : line)
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(logColor(for: line, isAgent: isAgentLine))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .id(idx)
                            }
                        }
                    }
                    .padding(8)
                }
                .onChange(of: store.logs.count) { _, newCount in
                    if newCount > 0 {
                        proxy.scrollTo(newCount - 1, anchor: .bottom)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wellBackground))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border, lineWidth: 1))
        }
        .padding(.horizontal, Theme.Metric.windowPad)
        .padding(.vertical, 8)
        .background(Theme.cardBackground)
    }

    private func logColor(for line: String, isAgent: Bool = false) -> Color {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.contains("[OK]") || trimmed == "[WATCH_BUILD_DONE]" || trimmed == "[WATCH_READY]" || trimmed.hasPrefix("[服务] BinTools 已就绪") {
            return .green
        }
        if trimmed.contains("[FAIL]") || trimmed.contains("[BLOCK]") || trimmed.contains("[ERROR]")
            || trimmed.contains("检查不通过") || trimmed.contains("找不到文件")
            || trimmed.contains("无法创建文件") || trimmed.contains("无法写入")
            || trimmed.contains("Fatal error") || trimmed.contains("Unhandled exception")
            || trimmed.contains("生成client bianray bin遇到错误")
            || trimmed.hasPrefix("[Sheet:")
            || (trimmed.contains(" Error)") && !trimmed.contains("无Error") && !trimmed.contains("0 Error)"))
            || line.hasPrefix("        | ") {
            return .red
        }
        if trimmed.contains("[WARN]") {
            return .orange
        }
        if trimmed.contains("(无Error)") || trimmed.contains("(无Warning)")
            || trimmed.contains("无法保存Rule文件缓存")
            || trimmed.hasPrefix("Time Cost[") || trimmed.hasPrefix("Last MakeBin") {
            return .secondary
        }
        return isAgent ? .indigo : .primary
    }
}
