import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - ⌘5 QA 御令台 · 服务器 GM 目录 + TID/RID 选择器（CL 246004 + CL 252198）

struct QagmCatalogWorkspace: View {
    @ObservedObject var store: QagmStore
    @ObservedObject var catalog: QagmCatalogStore
    let workspaceRoot: String
    @Binding var focusSearchToken: Int

    @State private var selectedCategory: String = "__all__"
    @State private var searchText: String = ""
    @State private var includePrivate: Bool = true
    @State private var selectedCommandName: String = ""
    @State private var paramValues: [String] = []
    @State private var paramError: String? = nil
    @State private var pickerContext: PickerSheetContext? = nil
    @FocusState private var searchFocused: Bool

    private struct PickerSheetContext: Identifiable {
        let id = UUID()
        let paramIndex: Int
        let title: String
        let isRid: Bool
        let multiple: Bool
        let maxCount: Int
        let choices: [QagmCatalogChoice]
        let sceneKey: String
    }

    private var selectedCommand: QagmCatalogCommand? {
        catalog.commands.first { $0.name == selectedCommandName }
    }

    private var filteredCommands: [QagmCatalogCommand] {
        let base = catalog.commands.filter { cmd in
            if !includePrivate && cmd.isPrivate { return false }
            if selectedCategory == "__favorites__" {
                return catalog.isFavorite(cmd)
            }
            if selectedCategory != "__all__" && cmd.category != selectedCategory {
                return false
            }
            return true
        }
        let query = QagmSearch(searchText)
        return query.rank(base) { cmd in
            query.score(fields: cmd.searchFields, context: cmd.searchContext)
        }
    }

    private var commandPreview: (text: String?, error: String?) {
        guard let cmd = selectedCommand else { return (nil, nil) }
        do {
            let formatted = try QagmCatalogFormatter.formatCommand(cmd, values: paramValues)
            return (formatted, nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 8) {
                Picker("", selection: $selectedCategory) {
                    Text("全部分类 (\(catalog.commands.count))").tag("__all__")
                    Text("★ 我的收藏 (\(catalog.favorites.count))").tag("__favorites__")
                    Divider()
                    ForEach(catalog.categories, id: \.self) { cat in
                        Text(cat).tag(cat)
                    }
                }
                .labelsHidden()
                .frame(width: 165)
                .controlSize(.small)

                TextField("中文同义词 / 命令字搜索（⌘K）…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .focused($searchFocused)
                    .frame(minWidth: 180)

                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                Toggle("显示内部 GM", isOn: $includePrivate)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))

                Spacer(minLength: 4)

                Button("重载") { catalog.reload() }
                    .controlSize(.small)
                Button("选择目录…") { pickCatalogFile() }
                    .controlSize(.small)
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            .background(Theme.cardBackground.opacity(0.6))

            Divider()

            if let err = catalog.loadError, !err.isEmpty {
                VStack(spacing: 10) {
                    Notice(icon: "exclamationmark.triangle.fill", color: .orange, text: err)
                    Button("手动选择 qagm_commands.json…") { pickCatalogFile() }
                        .buttonStyle(HIGProminentButtonStyle())
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    // Left: Command list
                    List(filteredCommands, selection: $selectedCommandName) { cmd in
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    if cmd.isPrivate {
                                        Pill(text: "内部", color: .orange)
                                    }
                                    Text(cmd.title.isEmpty ? cmd.name : cmd.title)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                }
                                HStack(spacing: 6) {
                                    Text(cmd.name)
                                        .font(Theme.monoSmall)
                                        .foregroundStyle(.secondary)
                                    if !cmd.aliases.isEmpty {
                                        Text("(\(cmd.aliases.joined(separator: ",")))")
                                            .font(Theme.monoSmall)
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            Spacer()
                            if catalog.isFavorite(cmd) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.yellow)
                            }
                        }
                        .padding(.vertical, 2)
                        .higHoverRow(selected: selectedCommandName == cmd.name, cornerRadius: 5)
                        .tag(cmd.name)
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                    .frame(minWidth: 260, idealWidth: 310, maxWidth: 400)
                    .onChange(of: selectedCommandName) { _, newName in
                        syncParamDraft(for: newName)
                    }

                    // Right: Detail & dynamic parameter form
                    ScrollView {
                        if let cmd = selectedCommand {
                            commandDetailPane(cmd)
                        } else {
                            HIGEmptyState(
                                icon: "books.vertical",
                                title: "服务器 GM 目录（\(catalog.loadedCount) 条指令 · \(catalog.tidTables.count) 张 TID 表）",
                                caption: "在左侧按中文同义词或命令字搜索，支持动态参数表单、XML TID 候选器与场景活体 RID 候选器。"
                            )
                        }
                    }
                    .frame(minWidth: 360, maxWidth: .infinity)
                }
            }
        }
        .onAppear {
            catalog.configureWorkspace(workspaceRoot)
            if selectedCommandName.isEmpty, let first = filteredCommands.first {
                selectedCommandName = first.name
                syncParamDraft(for: first.name)
            }
        }
        .onChange(of: focusSearchToken) { _, _ in
            searchFocused = true
        }
        .onChange(of: catalog.activeSceneKey) { _, _ in
            clearStaleRidInputs()
        }
        .sheet(item: $pickerContext) { ctx in
            QagmIdPickerSheet(
                title: ctx.title,
                choices: ctx.choices,
                multiple: ctx.multiple,
                maxCount: ctx.maxCount,
                isRid: ctx.isRid,
                store: store
            ) { picked in
                if ctx.paramIndex >= 0 && ctx.paramIndex < paramValues.count {
                    paramValues[ctx.paramIndex] = picked
                }
                pickerContext = nil
            }
        }
    }

    @ViewBuilder
    private func commandDetailPane(_ cmd: QagmCatalogCommand) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            Card(
                title: cmd.title.isEmpty ? cmd.name : "\(cmd.title) · \(cmd.name)",
                icon: "terminal.fill",
                subtitle: cmd.category
            ) {
                HStack(spacing: 6) {
                    if !cmd.service.isEmpty { Pill(text: cmd.service, color: .secondary) }
                    if cmd.isPrivate { Pill(text: "内部 GM", color: .orange) }
                    Button {
                        catalog.toggleFavorite(cmd)
                    } label: {
                        Label(catalog.isFavorite(cmd) ? "已收藏" : "收藏",
                              systemImage: catalog.isFavorite(cmd) ? "star.fill" : "star")
                            .font(.system(size: 11))
                    }
                    .controlSize(.small)
                }
            } content: {
                if !cmd.aliases.isEmpty {
                    Text("别名：\(cmd.aliases.joined(separator: ", "))")
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                }
                if !cmd.description.isEmpty {
                    Text(cmd.description)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                }
                if !cmd.notes.isEmpty {
                    Notice(icon: "info.circle.fill", color: .blue, text: cmd.notes)
                }
            }

            // Dynamic parameter form
            Card(title: "参数填写", icon: "slider.horizontal.3") {
                if let params = cmd.parameters {
                    if params.isEmpty {
                        Text("该 GM 指令无需参数，直接点击下方发送。")
                            .font(Theme.TypeStyle.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(params) { param in
                                parameterRow(cmd: cmd, param: param)
                            }
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text("原始参数")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 96, alignment: .leading)
                        TextField("可选，原样附加在命令后", text: bindingForParam(0))
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.mono)
                    }
                }
            }

            if let err = paramError, !err.isEmpty {
                Notice(icon: "exclamationmark.triangle.fill", color: .orange, text: err)
            }

            // Live preview & execute
            Card(title: "指令预览与下发", icon: "paperplane.fill") {
                let prev = commandPreview
                VStack(alignment: .leading, spacing: 8) {
                    Text(prev.text ?? (prev.error ?? "请填写必填参数"))
                        .font(Theme.mono)
                        .foregroundStyle(prev.text != nil ? Color.primary : Color.orange)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.wellBackground))
                        .textSelection(.enabled)

                    HStack(spacing: 8) {
                        Button("发送服务器 GM") {
                            guard let text = prev.text else { return }
                            Task { _ = await store.sendSingleGm(kind: "server", command: text) }
                        }
                        .buttonStyle(HIGProminentButtonStyle())
                        .disabled(prev.text == nil)

                        Button("复制指令") {
                            guard let text = prev.text else { return }
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            store.showNotice("已复制指令：\(text)", isError: false)
                        }
                        .disabled(prev.text == nil)

                        Button("清空参数") {
                            syncParamDraft(for: cmd.name)
                        }
                        Spacer()
                    }
                }
            }
        }
        .padding(Theme.Metric.windowPad)
    }

    @ViewBuilder
    private func parameterRow(cmd: QagmCatalogCommand, param: QagmCatalogParam) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(param.displayLabel)
                        .font(.system(size: 11.5, weight: .medium))
                    if param.optional {
                        Text("可选").font(.system(size: 9.5)).foregroundStyle(.secondary)
                    }
                }
                Text(param.spread ? "[int32,...]" : param.type)
                    .font(Theme.monoSmall)
                    .foregroundStyle(.tertiary)
            }
            .frame(width: 120, alignment: .leading)

            if !param.options.isEmpty {
                Picker("", selection: bindingForParam(param.index)) {
                    Text(param.optional ? "（留空跳过）" : "（请选择）").tag("")
                    ForEach(param.options) { opt in
                        Text(opt.display).tag(opt.key)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: .infinity)
            } else {
                TextField(
                    param.spread ? "如 [101,102]" : (param.optional ? "可选" : "输入 \(param.type)"),
                    text: bindingForParam(param.index)
                )
                .textFieldStyle(.roundedBorder)
                .font(Theme.mono)
            }

            if let src = param.source, src.isTid {
                Button("选 TID…") {
                    openTidPicker(cmd: cmd, param: param, source: src)
                }
                .controlSize(.small)
                .fixedSize()
            } else if let src = param.source, src.isRid {
                Button("选 RID…") {
                    openRidPicker(param: param, source: src)
                }
                .controlSize(.small)
                .fixedSize()
            }
        }
    }

    private func bindingForParam(_ index: Int) -> Binding<String> {
        Binding(
            get: { index < paramValues.count ? paramValues[index] : "" },
            set: { newVal in
                while paramValues.count <= index { paramValues.append("") }
                paramValues[index] = newVal
            }
        )
    }

    private func syncParamDraft(for commandName: String) {
        paramError = nil
        guard let cmd = catalog.commands.first(where: { $0.name == commandName }) else {
            paramValues = []
            return
        }
        let count = cmd.parameters?.count ?? 1
        paramValues = Array(repeating: "", count: max(count, 1))
    }

    private func clearStaleRidInputs() {
        guard let cmd = selectedCommand, let params = cmd.parameters else { return }
        for p in params where p.source?.isRid == true {
            if p.index < paramValues.count && !paramValues[p.index].isEmpty {
                paramValues[p.index] = ""
            }
        }
    }

    private func openTidPicker(cmd: QagmCatalogCommand, param: QagmCatalogParam, source: QagmCatalogParamSource) {
        paramError = nil
        var scope = ""
        if !source.scopeParam.isEmpty, let params = cmd.parameters,
           let parent = params.first(where: { $0.name == source.scopeParam }),
           parent.index < paramValues.count {
            scope = paramValues[parent.index].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var selectedTable = ""
        if !source.selectorParam.isEmpty, let params = cmd.parameters,
           let selParam = params.first(where: { $0.name == source.selectorParam }),
           selParam.index < paramValues.count {
            let key = paramValues[selParam.index].trimmingCharacters(in: .whitespacesAndNewlines)
            if let mapped = source.selectorCases[key] {
                selectedTable = mapped
            } else if key.isEmpty {
                paramError = "请先选择「\(selParam.displayLabel)」以确定对应的配置表"
                return
            }
        }

        let root = catalog.mergeXmlRoot
        let tables = catalog.tidTables
        let pType = param.spread ? "int32" : param.type
        let multiple = param.spread
        Task.detached(priority: .userInitiated) {
            do {
                let choices = try QagmTidXmlReader.readChoices(
                    mergeXmlRoot: root,
                    tables: tables,
                    source: source,
                    paramType: pType,
                    scope: scope,
                    selectedTable: selectedTable
                )
                await MainActor.run {
                    self.pickerContext = PickerSheetContext(
                        paramIndex: param.index,
                        title: "选择 \(param.displayLabel) (TID · \(choices.count) 项)",
                        isRid: false,
                        multiple: multiple,
                        maxCount: source.maxCount,
                        choices: choices,
                        sceneKey: ""
                    )
                }
            } catch {
                await MainActor.run { self.paramError = error.localizedDescription }
            }
        }
    }

    private func openRidPicker(param: QagmCatalogParam, source: QagmCatalogParamSource) {
        paramError = nil
        let multiple = (param.elementType == "uint64")
        Task {
            do {
                let snap = try await catalog.queryLiveRids(bridge: store.bridge, baseURL: store.bridgeURL)
                self.pickerContext = PickerSheetContext(
                    paramIndex: param.index,
                    title: "选取场景活体单位 (\(param.displayLabel) · \(snap.choices.count) 项)",
                    isRid: true,
                    multiple: multiple,
                    maxCount: source.maxCount,
                    choices: snap.choices,
                    sceneKey: snap.sceneKey
                )
            } catch {
                self.paramError = error.localizedDescription
            }
        }
    }

    private func pickCatalogFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        if !catalog.catalogPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: catalog.catalogPath).deletingLastPathComponent()
        }
        if panel.runModal() == .OK, let url = panel.url {
            catalog.reload(customPath: url.path)
        }
    }
}

// MARK: - TID / RID 候选器弹窗

private struct QagmIdPickerSheet: View {
    let title: String
    let choices: [QagmCatalogChoice]
    let multiple: Bool
    let maxCount: Int
    let isRid: Bool
    @ObservedObject var store: QagmStore
    let onAccept: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""
    @State private var selectedSingle: String = ""
    @State private var selectedMulti: [String] = []
    @State private var posHint: String = ""

    private var filtered: [QagmCatalogChoice] {
        let q = QagmSearch(searchText, minimumLength: isRid ? 3 : 2)
        return Array(q.rank(choices) { ch in
            if q.isExact(ch.value) { return Int.max }
            return q.score(fields: [ch.label, ch.value])
        }.prefix(500))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 14, weight: .semibold))
            TextField("按名称或 ID 模糊搜索（支持中文同义词）…", text: $searchText)
                .textFieldStyle(.roundedBorder)

            List(filtered) { item in
                HStack(spacing: 8) {
                    if multiple {
                        let checked = selectedMulti.contains(item.value)
                        Image(systemName: checked ? "checkmark.square.fill" : "square")
                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                    } else if selectedSingle == item.value {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(item.label)
                        .font(Theme.mono)
                        .lineLimit(1)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if multiple {
                        if let idx = selectedMulti.firstIndex(of: item.value) {
                            selectedMulti.remove(at: idx)
                        } else if maxCount <= 0 || selectedMulti.count < maxCount {
                            selectedMulti.append(item.value)
                        }
                    } else {
                        selectedSingle = item.value
                    }
                }
                .onTapGesture(count: 2) {
                    if !multiple {
                        onAccept(item.value)
                    }
                }
            }
            .listStyle(.inset)
            .frame(height: 300)

            HStack(spacing: 8) {
                if isRid {
                    Button("查看位置") {
                        let target = multiple ? (selectedMulti.last ?? "") : selectedSingle
                        guard !target.isEmpty else { return }
                        Task {
                            if let det = try? await store.bridge.getNpcDetail(baseURL: store.bridgeURL, rid: target, attrOffset: 0, attrLimit: 1, attrFilter: ""),
                               !det.localPos.isEmpty {
                                posHint = "位置：\(det.localPos)"
                            } else {
                                posHint = "位置不可用"
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(multiple ? selectedMulti.isEmpty : selectedSingle.isEmpty)
                }
                if !posHint.isEmpty {
                    Text(posHint).font(Theme.monoSmall).foregroundStyle(.secondary)
                } else if multiple {
                    Text("已选 \(selectedMulti.count)\(maxCount > 0 ? " / \(maxCount)" : "") 项")
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("取消") { dismiss() }
                Button("选定") {
                    if multiple {
                        onAccept("[\(selectedMulti.joined(separator: ","))]")
                    } else if !selectedSingle.isEmpty {
                        onAccept(selectedSingle)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(multiple ? selectedMulti.isEmpty : selectedSingle.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 560)
    }
}
