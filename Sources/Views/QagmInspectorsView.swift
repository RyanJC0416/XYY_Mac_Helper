import SwiftUI
import AppKit

// MARK: - NPC Debugger Workspace

private enum NpcMapScope: String, CaseIterable, Identifiable, Hashable {
    case inMap = "当前地图"
    case all = "全部地图"
    var id: String { rawValue }
}

private enum NpcDetailSubTab: String, CaseIterable, Identifiable, Hashable {
    case attrs = "属性面板"
    case goap = "GOAP 行为"
    case infos = "基础信息"
    var id: String { rawValue }
}

private enum NpcModalKind: String, Identifiable {
    case buff, intents, dispatch, instruct, sect
    var id: String { rawValue }
}

struct QagmNpcWorkspace: View {
    @ObservedObject var store: QagmStore

    @State private var search: String = ""
    @State private var mapScope: NpcMapScope = .inMap
    @State private var selectedTid: Int? = nil
    @State private var detailTab: NpcDetailSubTab = .attrs
    @State private var modalKind: NpcModalKind? = nil

    // Attr filter & pagination
    @State private var attrFilter: String = ""
    @State private var attrOffset: Int = 0
    @State private var editingAttr: QagmNpcAttr? = nil
    @State private var editingAttrValue: String = ""

    // GOAP state
    @State private var selectedGoapId: String = QagmGoapCatalog.all.first?.name ?? ""
    @State private var goapInputs: [String: String] = [:]

    // Modals draft
    @State private var buffTid = ""
    @State private var buffMs = "60000"
    @State private var diPkg = ""
    @State private var ittnMode = "kv"
    @State private var ittnExecutorTid = ""
    @State private var ittnKvArgs = ""
    @State private var ittnTreeId = ""
    @State private var confirmDeprecatedTree = false
    @State private var pendingDeprecatedTreeCmd = ""

    private var filteredTemplates: [QagmNpcTemplate] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tidExact: Int? = q.hasPrefix("tid:") ? Int(q.dropFirst(4).trimmingCharacters(in: .whitespaces)) : nil
        return store.npcTemplates.filter { t in
            if mapScope == .inMap && !t.inMap { return false }
            if let tidExact { return t.tid == tidExact }
            if !q.isEmpty {
                let hay = "\(t.tid) \(t.name) \(t.display) \(t.typeTitle)".lowercased()
                if !hay.contains(q) { return false }
            }
            return true
        }
    }

    private var groupedTemplates: [(typeTitle: String, items: [QagmNpcTemplate])] {
        let dict = Dictionary(grouping: filteredTemplates) { $0.typeTitle }
        return dict.keys.sorted().map { ($0, dict[$0] ?? []) }
    }

    private var selectedTemplate: QagmNpcTemplate? {
        store.npcTemplates.first { $0.tid == selectedTid }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Toolbar
            HStack(spacing: 8) {
                HIGSearchField(prompt: "搜索名称 / TID / tid:1001…", text: $search)
                    .frame(minWidth: 180, maxWidth: 280)

                HIGSegmentBar(items: NpcMapScope.allCases, selection: $mapScope, title: { $0.rawValue })

                Button("刷新模板") {
                    Task { await store.refreshNpcTemplates() }
                }
                .controlSize(.small)

                if let tid = selectedTid {
                    Button("传送至 TID \(tid)") {
                        Task { _ = await store.sendSingleGm(kind: "server", command: "mv_to_monster \(tid)") }
                    }
                    .controlSize(.small)
                }

                Spacer()

                Menu("高级 GM") {
                    Button("意图总览 (/npc/intents)…") {
                        Task {
                            if let res = try? await store.bridge.getNpcIntents(baseURL: store.bridgeURL), res.ok {
                                store.npcIntents = res.items
                            }
                            modalKind = .intents
                        }
                    }
                    Button("事件链与派发 (di_*)…") { modalKind = .dispatch }
                    Button("意图直下发 (editor_ai_instruct_*)…") { modalKind = .instruct }
                    Button("门派任务 GM 说明…") { modalKind = .sect }
                }
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            .background(Theme.cardBackground.opacity(0.6))

            Divider()

            HSplitView {
                // Left: Template Tree
                Group {
                    if groupedTemplates.isEmpty {
                        HIGEmptyState(
                            icon: "person.2.slash",
                            title: store.npcTemplates.isEmpty ? "尚未加载 NPC 模板" : "无匹配 NPC",
                            caption: store.npcTemplates.isEmpty ? "连接 Unity 桥接后自动加载或点击「刷新模板」。" : "可尝试切到「全部地图」或清空搜索。"
                        )
                    } else {
                        List(selection: $selectedTid) {
                            ForEach(groupedTemplates, id: \.typeTitle) { grp in
                                Section("\(grp.typeTitle) (\(grp.items.count))") {
                                    ForEach(grp.items) { t in
                                        HStack(spacing: 6) {
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(t.display.isEmpty ? t.name : t.display)
                                                    .font(.system(size: 12))
                                                    .lineLimit(1)
                                                Text("tid:\(t.tid)")
                                                    .font(Theme.monoSmall)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            if t.inMap {
                                                Pill(text: "在图", color: .green)
                                            }
                                        }
                                        .padding(.vertical, 2)
                                        .higHoverRow(selected: selectedTid == t.tid, cornerRadius: 5)
                                        .tag(t.tid)
                                    }
                                }
                            }
                        }
                        .listStyle(.inset)
                        .scrollContentBackground(.hidden)
                        .background(Theme.canvasBackground)
                        .onChange(of: selectedTid) { _, newTid in
                            guard let newTid else { return }
                            attrOffset = 0
                            attrFilter = ""
                            Task { await store.resolveAndLoadNpcDetail(tid: newTid) }
                        }
                    }
                }
                .frame(minWidth: 230, idealWidth: 265, maxWidth: 340)

                // Right: Detail Inspector
                npcInspectorDetail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            buffTid = store.settings.lastBuffTid
            buffMs = store.settings.lastBuffMs.isEmpty ? "60000" : store.settings.lastBuffMs
            if store.isConnected && store.npcTemplates.isEmpty {
                Task { await store.refreshNpcTemplates() }
            }
        }
        .sheet(item: $modalKind) { kind in
            npcModalSheet(kind)
        }
    }

    @ViewBuilder
    private var npcInspectorDetail: some View {
        if let det = store.npcDetail {
            VStack(spacing: 0) {
                // Unit header & quick actions
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(det.name.isEmpty ? "NPC" : det.name)
                            .font(.system(size: 15, weight: .semibold))
                        Pill(text: "TID \(det.tid)", color: .blue)
                        Text("RID \(det.rid)")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Spacer()
                        Button("BUFF GM") { modalKind = .buff }.controlSize(.small)
                        Button("复制全部") {
                            Task { await store.copyAllNpcDetail(rid: det.rid) }
                        }
                        .controlSize(.small)
                        Button("刷新详情") {
                            Task { await store.loadNpcDetail(rid: det.rid, attrOffset: attrOffset, attrFilter: attrFilter) }
                        }
                        .controlSize(.small)
                    }

                    Text("LocalPos: \(det.localPos)   ·   ServerPos: \(det.serverPos)")
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    // Quick actions bar
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            npcActionBtn("瞬移背后") {
                                _ = await store.sendSingleGm(kind: "client", command: "npcdbg tp \(det.rid)")
                            }
                            npcActionBtn("传送到 NPC") {
                                _ = await store.sendSingleGm(kind: "server", command: "mv_to_monster \(det.tid)")
                            }
                            npcActionBtn("拉到身边") {
                                _ = await store.sendSingleGm(kind: "server", command: "mon_drag_to_actor \(det.rid)")
                            }
                            npcActionBtn("跟随 (Editor)") {
                                _ = await store.sendSingleGm(kind: "client", command: "npcdbg follow \(det.tid)")
                            }
                            npcActionBtn("击杀") {
                                _ = await store.sendSingleGm(kind: "server", command: "unit_dead_injured \(det.rid) \(det.rid)")
                            }
                            npcActionBtn("复活") {
                                _ = await store.sendSingleGm(kind: "server", command: "unit_rebirth \(det.rid)")
                            }
                            npcActionBtn("自杀") {
                                _ = await store.sendSingleGm(kind: "server", command: "suicide")
                            }
                            npcActionBtn("刷新门派任务") {
                                guard det.tid > 0 else {
                                    store.showNotice("该 NPC 无有效配置 TID（tid=\(det.tid)），无法发送 sect_get_npc_task", isError: true)
                                    return
                                }
                                _ = await store.sendSingleGm(kind: "server", command: "sect_get_npc_task \(det.tid)")
                            }
                        }
                    }

                    HIGSegmentBar(items: NpcDetailSubTab.allCases, selection: $detailTab, title: { $0.rawValue })
                }
                .padding(12)
                .background(Theme.cardBackground.opacity(0.6))

                Divider()

                switch detailTab {
                case .attrs: npcAttrsPane(det)
                case .goap: npcGoapPane(rid: det.rid, tid: det.tid)
                case .infos: npcInfosPane(det)
                }
            }
        } else if let tpl = selectedTemplate {
            VStack(spacing: 12) {
                HIGEmptyState(
                    icon: "person.fill.questionmark",
                    title: "\(tpl.display.isEmpty ? tpl.name : tpl.display) (tid:\(tpl.tid)) 未在附近实例中",
                    caption: "可将其从当前或预设位置拉到身边并重新加载，或查看 GOAP 执行。"
                ) {
                    HStack(spacing: 8) {
                        Button("按 TID 拉到身边") {
                            Task {
                                _ = await store.sendSingleGm(kind: "server", command: "mon_drag_to_actor_by_tid \(tpl.tid)")
                                try? await Task.sleep(for: .milliseconds(600))
                                await store.resolveAndLoadNpcDetail(tid: tpl.tid)
                            }
                        }
                        .buttonStyle(HIGProminentButtonStyle())
                        Button("重新查询实例") {
                            Task { await store.resolveAndLoadNpcDetail(tid: tpl.tid) }
                        }
                    }
                }
            }
        } else {
            HIGEmptyState(
                icon: "person.text.rectangle",
                title: "选择左侧 NPC 模板",
                caption: "查看单位坐标、修改服务器/客户端属性、执行 29 项 GOAP 行为测试与挂载 Buff。"
            )
        }
    }

    private func npcActionBtn(_ title: String, action: @escaping () async -> Void) -> some View {
        Button(title) { Task { await action() } }
            .controlSize(.small)
            .fixedSize()
    }

    @ViewBuilder
    private func npcAttrsPane(_ det: QagmNpcDetailResponse) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HIGSearchField(prompt: "过滤属性名 / ID / 中文名…", text: $attrFilter)
                    .frame(maxWidth: 260)
                    .onSubmit {
                        attrOffset = 0
                        Task { await store.loadNpcDetail(rid: det.rid, attrOffset: 0, attrFilter: attrFilter) }
                    }
                Button("筛选") {
                    attrOffset = 0
                    Task { await store.loadNpcDetail(rid: det.rid, attrOffset: 0, attrFilter: attrFilter) }
                }
                .controlSize(.small)

                Spacer()

                Text("第 \(attrOffset / 50 + 1) 页 · 共 \(det.attrTotal) 条")
                    .font(Theme.monoSmall)
                    .foregroundStyle(.secondary)
                Button("上一页") {
                    let prev = max(0, attrOffset - 50)
                    attrOffset = prev
                    Task { await store.loadNpcDetail(rid: det.rid, attrOffset: prev, attrFilter: attrFilter) }
                }
                .controlSize(.small)
                .disabled(attrOffset <= 0)
                Button("下一页") {
                    let next = attrOffset + 50
                    attrOffset = next
                    Task { await store.loadNpcDetail(rid: det.rid, attrOffset: next, attrFilter: attrFilter) }
                }
                .controlSize(.small)
                .disabled(!det.hasMore)
            }
            .padding(10)
            Divider()

            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(det.attrs) { attr in
                        HStack(spacing: 8) {
                            Text("\(attr.attrId)").font(Theme.monoSmall).foregroundStyle(.tertiary).frame(width: 56, alignment: .leading)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(attr.label.isEmpty ? attr.attrName : "\(attr.label) (\(attr.attrName))")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                Text("\(attr.scope) · \(attr.dataType)")
                                    .font(Theme.monoSmall)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Text(attr.value)
                                .font(Theme.mono)
                                .textSelection(.enabled)
                            if attr.editable {
                                Button("改值") {
                                    editingAttr = attr
                                    editingAttrValue = attr.curValue.isEmpty ? attr.value : attr.curValue
                                }
                                .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardBackground))
                    }
                }
                .padding(10)
            }
        }
        .popover(item: $editingAttr) { attr in
            VStack(alignment: .leading, spacing: 10) {
                Text("修改属性 \(attr.attrName) (\(attr.attrId))")
                    .font(.system(size: 12.5, weight: .semibold))
                if !attr.editHint.isEmpty {
                    Text(attr.editHint).font(Theme.TypeStyle.caption).foregroundStyle(.secondary)
                }
                TextField("新值", text: $editingAttrValue)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.mono)
                HStack {
                    Spacer()
                    Button("取消") { editingAttr = nil }
                    Button("发送设置") {
                        let cmd: String
                        let v = editingAttrValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if attr.commandKind == "client" && attr.dataType.lowercased() == "str" {
                            let encoded = QagmCommandParser.encodeClientStringAttr(v)
                            cmd = "npcdbg setattr \(det.rid) \(attr.attrId) str \(encoded)"
                        } else if !attr.setCmd.isEmpty {
                            cmd = "\(attr.setCmd) \(v)"
                        } else if attr.commandKind == "client" {
                            cmd = "npcdbg setattr \(det.rid) \(attr.attrId) \(attr.dataType) \(v)"
                        } else {
                            cmd = "set_attr \(det.rid) \(attr.attrId) \(v)"
                        }
                        let kind = attr.commandKind
                        editingAttr = nil
                        Task {
                            _ = await store.sendSingleGm(kind: kind, command: cmd)
                            try? await Task.sleep(for: .milliseconds(300))
                            await store.loadNpcDetail(rid: det.rid, attrOffset: attrOffset, attrFilter: attrFilter)
                        }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                }
            }
            .padding(14)
            .frame(width: 340)
        }
    }

    @ViewBuilder
    private func npcGoapPane(rid: String, tid: Int) -> some View {
        let def = QagmGoapCatalog.all.first { $0.name == selectedGoapId } ?? QagmGoapCatalog.all[0]
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Card(title: "NPC GOAP 行为执行", icon: "figure.walk.motion") {
                    HStack(spacing: 8) {
                        Picker("选择行为", selection: $selectedGoapId) {
                            ForEach(QagmGoapCatalog.all) { a in
                                Text("\(a.display) (\(a.name))").tag(a.name)
                            }
                        }
                        .frame(maxWidth: 320)

                        Toggle("先拉 NPC 到身边", isOn: $store.settings.goapDragFirst)
                            .toggleStyle(.checkbox)
                            .font(Theme.TypeStyle.caption)
                            .onChange(of: store.settings.goapDragFirst) { _, _ in store.saveSettings() }

                        Spacer()

                        Button("goap_replan") {
                            Task { _ = await store.sendSingleGm(kind: "server", command: "goap_replan \(rid)") }
                        }
                        .controlSize(.small)
                    }

                    Text(def.desc)
                        .font(Theme.TypeStyle.caption)
                        .foregroundStyle(.secondary)

                    if !def.fields.isEmpty {
                        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
                            ForEach(def.fields) { field in
                                let key = "\(def.name).\(field.key)"
                                GridRow {
                                    Text(field.label)
                                        .font(Theme.TypeStyle.caption)
                                        .foregroundStyle(.secondary)
                                    TextField(field.hint, text: Binding(
                                        get: { goapInputs[key] ?? field.defaultValue },
                                        set: { goapInputs[key] = $0 }
                                    ))
                                    .textFieldStyle(.roundedBorder)
                                    .font(Theme.mono)
                                }
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            var values: [String: String] = [:]
                            for f in def.fields {
                                values[f.key] = goapInputs["\(def.name).\(f.key)"] ?? f.defaultValue
                            }
                            Task { await store.executeGoapAction(def, npcRid: rid, npcTid: tid, values: values) }
                        } label: {
                            Label(store.goapBusy ? "执行中…" : "执行行为", systemImage: "play.fill")
                        }
                        .buttonStyle(HIGProminentButtonStyle())
                        .controlSize(.regular)

                        if !store.goapStatusText.isEmpty {
                            Text(store.goapStatusText)
                                .font(Theme.TypeStyle.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.top, 4)
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func npcInfosPane(_ det: QagmNpcDetailResponse) -> some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(det.infos) { kv in
                    HStack(spacing: 8) {
                        Text(kv.label).font(Theme.TypeStyle.caption).foregroundStyle(.secondary).frame(width: 140, alignment: .leading)
                        Text(kv.value).font(Theme.mono).textSelection(.enabled)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.cardBackground))
                }
            }
            .padding(12)
        }
    }

    @ViewBuilder
    private func npcModalSheet(_ kind: NpcModalKind) -> some View {
        let rid = store.npcDetail?.rid ?? ""
        VStack(alignment: .leading, spacing: 12) {
            switch kind {
            case .buff:
                Text("BUFF GM · RID \(rid)").font(.system(size: 14, weight: .semibold))
                TextField("Buff TID", text: $buffTid).textFieldStyle(.roundedBorder).font(Theme.mono)
                TextField("持续毫秒 (ms)", text: $buffMs).textFieldStyle(.roundedBorder).font(Theme.mono)
                HStack {
                    Button("移除 Buff") {
                        Task { _ = await store.sendSingleGm(kind: "server", command: "del_buff \(buffTid) \(rid)") }
                    }
                    Spacer()
                    Button("关闭") { modalKind = nil }
                    Button("添加 Buff") {
                        store.settings.lastBuffTid = buffTid
                        store.settings.lastBuffMs = buffMs
                        store.saveSettings()
                        Task {
                            _ = await store.sendSingleGm(kind: "server", command: "add_buff \(buffTid) \(rid) \(buffMs)")
                            modalKind = nil
                        }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                }
            case .intents:
                HStack {
                    Text("意图总览 (/npc/intents)").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Button("关闭") { modalKind = nil }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(store.npcIntents) { kv in
                            Text("\(kv.label): \(kv.value)").font(Theme.monoSmall).textSelection(.enabled)
                        }
                    }
                }
                .frame(minHeight: 220)
            case .dispatch:
                Text("事件链与派发 (di_*)").font(.system(size: 14, weight: .semibold))
                HStack(spacing: 8) {
                    Button("di_start") { Task { _ = await store.sendSingleGm(kind: "server", command: "di_start") } }
                    Button("di_stop") { Task { _ = await store.sendSingleGm(kind: "server", command: "di_stop") } }
                    Button("di_dispatch") { Task { _ = await store.sendSingleGm(kind: "server", command: "di_dispatch") } }
                }
                TextField("事件包名（di_stop_current_pkg <pkg>）", text: $diPkg).textFieldStyle(.roundedBorder).font(Theme.mono)
                HStack {
                    Spacer()
                    Button("关闭") { modalKind = nil }
                    Button("停指定包") {
                        Task { _ = await store.sendSingleGm(kind: "server", command: "di_stop_current_pkg \(diPkg)") }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                }
            case .instruct:
                Text("意图直下发 · RID \(rid)").font(.system(size: 14, weight: .semibold))
                Picker("", selection: $ittnMode) {
                    Text("editor_ai_instruct_unit_kv").tag("kv")
                    Text("editor_ai_instruct_tree").tag("tree")
                }
                .pickerStyle(.segmented)
                if ittnMode == "kv" {
                    TextField("执行器 tid", text: $ittnExecutorTid).textFieldStyle(.roundedBorder).font(Theme.mono)
                    TextField("参数 k=v（空格分隔）", text: $ittnKvArgs).textFieldStyle(.roundedBorder).font(Theme.mono)
                } else {
                    TextField("行为树 ID", text: $ittnTreeId).textFieldStyle(.roundedBorder).font(Theme.mono)
                }
                HStack {
                    Spacer()
                    Button("关闭") { modalKind = nil }
                    Button("下发") {
                        if ittnMode == "kv" {
                            let cmd = "editor_ai_instruct_unit_kv \(rid) \(ittnExecutorTid) \(ittnKvArgs)"
                            Task { _ = await store.sendSingleGm(kind: "server", command: cmd) }
                        } else {
                            pendingDeprecatedTreeCmd = "editor_ai_instruct_tree \(rid) \(ittnTreeId)"
                            confirmDeprecatedTree = true
                        }
                    }
                    .buttonStyle(HIGProminentButtonStyle())
                }
                .alert("确认下发已废弃指令 editor_ai_instruct_tree？", isPresented: $confirmDeprecatedTree) {
                    Button("仍要发送", role: .destructive) {
                        let cmd = pendingDeprecatedTreeCmd
                        Task { _ = await store.sendSingleGm(kind: "server", command: cmd) }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("editor_ai_instruct_tree 已不在现服 GM 目录中，且参数存在歧义。确定要发送：\n\(pendingDeprecatedTreeCmd)")
                }
            case .sect:
                Text("门派任务 GM 说明").font(.system(size: 14, weight: .semibold))
                Text("常用命令：\n• 刷新单个 NPC 门派任务：sect_get_npc_task <npc_tid>（注意：参数为配置 TID，非实例 RID）\n• 添加门派任务：sect_add_task <参数>")
                    .font(Theme.mono)
                    .textSelection(.enabled)
                HStack {
                    Spacer()
                    Button("关闭") { modalKind = nil }
                }
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}

// MARK: - Mission Debugger Workspace (600ms Live + Real-Complete + Skip CS + Catalog + AutoRun)

struct QagmMissionWorkspace: View {
    @ObservedObject var store: QagmStore
    @ObservedObject var autoRun: QagmMissionAutoRunController
    let workspaceRoot: String

    @State private var filterText = ""
    @State private var lockCurrent = true
    @State private var expandAllSteps = false
    @State private var showQuestGmPopover = false
    @State private var showMissionCatalogSheet = false

    // Quest GM popover inputs
    @State private var questId = ""
    @State private var commitSuccess = true
    @State private var stepSuccess = true
    @State private var confirmResetSingle = false
    @State private var pendingResetSingleId = ""
    @State private var confirmResetAll = false
    @State private var confirmEndAutoRun = false

    private var selectedMissionItem: QagmMissionListItem? {
        store.missionList?.items.first(where: { $0.id == store.missionSelectedKey })
    }

    private var filteredMissions: [QagmMissionListItem] {
        let items = store.missionList?.items ?? []
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.n.lowercased().contains(q) || "\($0.gid)".contains(q) || $0.rid.lowercased().contains(q)
        }
    }

    private func items(k: String, c: String? = nil) -> [QagmMissionListItem] {
        filteredMissions.filter { $0.k == k && (c == nil || $0.c == c) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            HStack(spacing: 8) {
                HIGSearchField(prompt: "筛选任务名 / GID / RID…", text: $filterText)
                    .frame(minWidth: 170, maxWidth: 260)

                Toggle("锁定当前任务", isOn: $lockCurrent).toggleStyle(.checkbox).font(Theme.TypeStyle.caption)
                Toggle("展开步骤", isOn: $expandAllSteps).toggleStyle(.checkbox).font(Theme.TypeStyle.caption)

                Button(store.missionPaused ? "恢复轮询" : "暂停轮询") {
                    store.missionPaused.toggle()
                }
                .controlSize(.small)

                Button("立即刷新") {
                    Task { await store.pollMissionTick() }
                }
                .controlSize(.small)

                Spacer()

                Button {
                    if autoRun.catalog == nil {
                        autoRun.loadCatalog(workspaceRoot: workspaceRoot, checkP4: true)
                    }
                    showMissionCatalogSheet = true
                } label: {
                    Label("任务目录", systemImage: "books.vertical")
                }
                .controlSize(.small)

                Button {
                    showQuestGmPopover.toggle()
                } label: {
                    Label("任务 GM", systemImage: "scroll")
                }
                .controlSize(.small)
                .popover(isPresented: $showQuestGmPopover, arrowEdge: .bottom) {
                    questGmPopover
                }
            }
            .padding(.horizontal, Theme.Metric.windowPad)
            .padding(.vertical, 8)
            .background(Theme.cardBackground.opacity(0.6))

            Divider()

            HSplitView {
                // Left: Mission Tree
                Group {
                    if filteredMissions.isEmpty {
                        HIGEmptyState(
                            icon: "list.bullet.indent",
                            title: "暂无任务数据",
                            caption: store.missionList?.inGame == false ? "游戏未进入场景（inGame=false）。" : "等待 /mission/list (600ms 实时同步)…"
                        )
                    } else {
                        List(selection: $store.missionSelectedKey) {
                            missionSection("进行中 · 界面可见", items: items(k: "o", c: "vis"))
                            missionSection("进行中 · LLM", items: items(k: "o", c: "llm"))
                            missionSection("进行中 · 隐藏", items: items(k: "o", c: "hid"))
                            missionSection("已完成", items: items(k: "s"))
                            missionSection("已失败", items: items(k: "f"))
                        }
                        .listStyle(.inset)
                        .scrollContentBackground(.hidden)
                        .background(Theme.canvasBackground)
                        .onChange(of: store.missionSelectedKey) { _, _ in
                            Task { await store.pollMissionTick() }
                        }
                    }
                }
                .frame(minWidth: 230, idealWidth: 270, maxWidth: 340)

                // Right: AutoRun Strip + RC & CS Control Strip + Steps + Event Logs
                VStack(spacing: 0) {
                    autoRunControlStrip
                    Divider()
                    realCompleteAndCutsceneStrip
                    Divider()

                    VSplitView {
                        ScrollView {
                            if let det = store.missionDetail {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 8) {
                                        Text(det.name.isEmpty ? "任务 GID \(det.gid)" : det.name)
                                            .font(.system(size: 14, weight: .semibold))
                                        Pill(text: "GID \(det.gid)", color: .blue)
                                        Pill(text: det.gstText.isEmpty ? det.gst : det.gstText, color: .secondary)
                                        Spacer()
                                        Text("CurStep: \(det.cur) · RID \(det.curRid)")
                                            .font(Theme.monoSmall)
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                    }

                                    ForEach(det.steps) { st in
                                        if expandAllSteps || st.isCur {
                                            stepCard(st, missionRid: det.curRid)
                                        }
                                    }
                                }
                                .padding(12)
                            } else {
                                HIGEmptyState(icon: "arrow.left", title: "在左侧选择一个任务", caption: "查看步骤、目标进度并可执行真完成 / 跳过过场。")
                            }
                        }
                        .frame(minHeight: 160, maxHeight: .infinity)

                        // Bottom events & RC logs
                        missionLogsStrip
                            .frame(minHeight: 100, idealHeight: 145, maxHeight: 240)
                    }
                }
            }
        }
        .alert("确认重置单个任务 \(pendingResetSingleId)？", isPresented: $confirmResetSingle) {
            Button("确认重置 (rq)", role: .destructive) {
                let id = pendingResetSingleId
                Task { _ = await store.sendSingleGm(kind: "server", command: "rq \(id)") }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将发送 rq \(pendingResetSingleId) 重置该单个任务（已修复旧版误发 quest_reset 清空全任务的问题）。")
        }
        .alert("确认重置全部任务？", isPresented: $confirmResetAll) {
            Button("确认重置", role: .destructive) {
                Task { _ = await store.sendSingleGm(kind: "server", command: "quest_reset_all") }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将发送 quest_reset_all 清除当前角色所有任务状态。")
        }
        .alert("结束自动跑测并清除本机断点？", isPresented: $confirmEndAutoRun) {
            Button("结束并清除断点", role: .destructive) {
                autoRun.clearCheckpoint(message: "已结束自动跑测")
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清除本机断点记录，不会影响游戏内已完成进度。")
        }
        .sheet(isPresented: $showMissionCatalogSheet) {
            QagmMissionCatalogSheet(autoRun: autoRun, workspaceRoot: workspaceRoot) { pickedId in
                autoRun.goalInput = "\(pickedId)"
                showMissionCatalogSheet = false
            }
        }
        .onAppear {
            store.startMissionPolling()
            if autoRun.catalog == nil && !workspaceRoot.isEmpty {
                autoRun.loadCatalog(workspaceRoot: workspaceRoot, checkP4: false)
            }
        }
        .onDisappear {
            autoRun.pause(reason: "离开任务调试，已自动暂停并保留断点", store: store)
            store.stopMissionPolling()
        }
    }

    private var autoRunControlStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("自动跑测（组/子 ID）")
                    .font(.system(size: 11, weight: .semibold))
                TextField("目标组或子 ID", text: $autoRun.goalInput)
                    .textFieldStyle(.roundedBorder)
                    .font(Theme.mono)
                    .frame(width: 110)
                    .disabled(autoRun.isRunning || autoRun.savedCheckpoint != nil)

                Button("选目录…") {
                    if autoRun.catalog == nil || autoRun.catalog?.p4Checked == false {
                        autoRun.loadCatalog(workspaceRoot: workspaceRoot, checkP4: true)
                    }
                    showMissionCatalogSheet = true
                }
                .controlSize(.small)
                .disabled(autoRun.isRunning || autoRun.savedCheckpoint != nil)

                Picker("推进间隔", selection: $autoRun.delaySeconds) {
                    ForEach(0...30, id: \.self) { s in
                        Text("\(s) 秒").tag(s)
                    }
                }
                .frame(width: 122)
                .controlSize(.small)
                .disabled(autoRun.isRunning)

                Toggle("跳过剧情", isOn: $autoRun.skipCutscene)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .disabled(autoRun.isRunning)

                Spacer()

                Button(autoRun.isRunning ? "运行中…" : (autoRun.savedCheckpoint != nil ? "断点续跑" : "开始")) {
                    autoRun.start(store: store, selectedMission: selectedMissionItem)
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)
                .disabled(autoRun.isRunning)

                Button("暂停跑测") {
                    autoRun.pause(reason: "已手动暂停", store: store)
                }
                .controlSize(.small)
                .disabled(!autoRun.isRunning)

                Button("结束") {
                    if autoRun.isRunning {
                        autoRun.pause(reason: "暂停等待确认，取消后可续跑", store: store)
                    }
                    confirmEndAutoRun = true
                }
                .controlSize(.small)
                .disabled(!autoRun.isRunning && autoRun.savedCheckpoint == nil)
            }

            HStack(spacing: 8) {
                StatusDot(on: autoRun.isRunning, size: 6, pulsing: autoRun.isRunning)
                Text(autoRun.statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(autoRun.statusIsWarning ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .help(autoRun.statusText)
                Spacer()
                if let cat = autoRun.catalog {
                    Text(cat.summary)
                        .font(Theme.monoSmall)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.headerBackground.opacity(0.8))
    }

    @ViewBuilder
    private func missionSection(_ title: String, items: [QagmMissionListItem]) -> some View {
        if !items.isEmpty {
            Section("\(title) (\(items.count))") {
                ForEach(items) { m in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(m.n.isEmpty ? "GID \(m.gid)" : m.n).font(.system(size: 12)).lineLimit(1)
                            Text("GID \(m.gid) · Step \(m.step) · \(m.st)")
                                .font(Theme.monoSmall)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if m.trk {
                            Image(systemName: "location.fill").font(.system(size: 9)).foregroundStyle(.blue)
                        }
                    }
                    .padding(.vertical, 2)
                    .higHoverRow(selected: store.missionSelectedKey == m.id, cornerRadius: 5)
                    .tag(m.id)
                }
            }
        }
    }

    private var realCompleteAndCutsceneStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Real-Complete:").font(.system(size: 11, weight: .semibold))
                Pill(text: store.missionRc.state, color: store.missionRc.state == "running" ? .orange : (store.missionRc.state == "finished" ? .green : .secondary))
                if !store.missionRc.status.isEmpty {
                    Text(store.missionRc.status).font(Theme.monoSmall).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()

                Button("整步真完成") {
                    guard let det = store.missionDetail, !det.curRid.isEmpty else {
                        store.showNotice("请先选中一个进行中的任务", isError: true); return
                    }
                    Task { await store.startRealComplete(rid: det.curRid, step: det.cur, mode: "step") }
                }
                .buttonStyle(HIGProminentButtonStyle())
                .controlSize(.small)

                Button("停止") { Task { await store.stopRealComplete() } }.controlSize(.small)
                Button("清空") { Task { await store.clearRealComplete() } }.controlSize(.small)
            }

            HStack(spacing: 8) {
                Image(systemName: store.missionCs.playing ? "film.fill" : "film")
                    .font(.system(size: 11))
                    .foregroundStyle(store.missionCs.playing ? .orange : .secondary)
                Text(store.missionCs.playing ? "过场播放中: \(store.missionCs.names) (\(store.missionCs.skippable ? "可跳过" : store.missionCs.reason))" : "当前无过场动画")
                    .font(Theme.TypeStyle.caption)
                    .foregroundStyle(store.missionCs.playing ? Color.primary : Color.secondary)
                    .lineLimit(1)
                Spacer()
                Button("跳过过场 (Skip CS)") {
                    Task { await store.skipCutscene() }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.cardBackground.opacity(0.6))
    }

    @ViewBuilder
    private func stepCard(_ st: QagmMissionStep, missionRid: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Step \(st.tid)\(st.name.isEmpty ? "" : " · \(st.name)")")
                    .font(.system(size: 12.5, weight: .semibold))
                if st.isCur { Pill(text: "当前步", color: .blue) }
                Pill(text: st.st, color: .secondary)
                Spacer()
            }
            ForEach(st.objs) { obj in
                HStack(spacing: 8) {
                    Image(systemName: obj.done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 11))
                        .foregroundStyle(obj.done ? .green : .secondary)
                    Text("[\(obj.i)] \(obj.type)\(obj.desc.isEmpty ? "" : " · \(obj.desc)")")
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                    if obj.opt { Pill(text: "可选", color: .secondary) }
                    Spacer()
                    Text("\(obj.p)/\(obj.r)").font(Theme.monoSmall).foregroundStyle(.secondary)
                    if st.isCur && obj.rcOk && !obj.done {
                        Button("单目标真完成") {
                            Task { await store.startRealComplete(rid: missionRid, step: st.tid, mode: "target", index: obj.i) }
                        }
                        .controlSize(.mini)
                    } else if !obj.rc.isEmpty {
                        Text(obj.rc).font(Theme.monoSmall).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(st.isCur ? Color.accentColor.opacity(0.06) : Theme.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(st.isCur ? Color.accentColor.opacity(0.3) : Theme.border, lineWidth: 1))
    }

    private var missionLogsStrip: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(store.missionRc.logs.reversed()) { log in
                    Text("[\(log.t)] [RC:\(log.sev)] gid=\(log.gid) step=\(log.step) \(log.msg)")
                        .font(Theme.monoSmall)
                        .foregroundStyle(log.sev == "error" ? Color.red : (log.sev == "warning" ? Color.orange : Color.primary))
                        .textSelection(.enabled)
                }
                ForEach(store.missionEvents.reversed()) { ev in
                    Text("[\(ev.t)] [\(ev.kind)] gid=\(ev.gid) \(ev.g) step=\(ev.step) \(ev.msg)")
                        .font(Theme.monoSmall)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .onTapGesture(count: 2) {
                            if let match = store.missionList?.items.first(where: { $0.gid == ev.gid }) {
                                store.missionSelectedKey = match.id
                            }
                        }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.wellBackground)
    }

    private var questGmPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("任务 GM 快捷命令").font(.system(size: 13, weight: .semibold))
            TextField("任务 TID / ID", text: $questId).textFieldStyle(.roundedBorder).font(Theme.mono)
            HStack(spacing: 6) {
                Button("接取 quest_accept") {
                    Task { _ = await store.sendSingleGm(kind: "server", command: "quest_accept \(questId)") }
                }
                .controlSize(.small)
                Button("重置单任务 (rq)…") {
                    let trimmed = questId.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, Int(trimmed) != nil else {
                        store.showNotice("请先输入要重置的单个任务 ID（数字）", isError: true)
                        return
                    }
                    pendingResetSingleId = trimmed
                    showQuestGmPopover = false
                    confirmResetSingle = true
                }
                .controlSize(.small)
            }
            HStack(spacing: 6) {
                Toggle("成功", isOn: $commitSuccess).toggleStyle(.checkbox).font(Theme.TypeStyle.caption)
                Button("提交 quest_commit") {
                    Task { _ = await store.sendSingleGm(kind: "server", command: "quest_commit \(questId) \(commitSuccess ? 1 : 0)") }
                }
                .controlSize(.small)
                Spacer()
                Button("步进 quest_step") {
                    Task { _ = await store.sendSingleGm(kind: "server", command: "quest_step \(questId) \(commitSuccess ? 1 : 0)") }
                }
                .controlSize(.small)
            }
            Divider()
            HStack {
                Spacer()
                Button("重置全部任务 (quest_reset_all)…", role: .destructive) {
                    showQuestGmPopover = false
                    confirmResetAll = true
                }
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}

// MARK: - 任务目录选择弹窗（支持组 ID 或具体步骤子 ID 一键选为跑测目标）

private struct QagmMissionCatalogSheet: View {
    @ObservedObject var autoRun: QagmMissionAutoRunController
    let workspaceRoot: String
    let onPick: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""
    @State private var selectedEntryId: Int? = nil
    @State private var selectedStepId: Int = 0   // 0 = entire group

    private var filteredRows: [QagmMissionCatalogEntry] {
        (autoRun.catalog?.rows ?? []).filter { $0.matches(searchText) }
    }

    private var selectedEntry: QagmMissionCatalogEntry? {
        filteredRows.first { $0.id == selectedEntryId }
            ?? autoRun.catalog?.rows.first { $0.id == selectedEntryId }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("任务目录（authored-json + 只读 P4 版本核验）")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button {
                    autoRun.loadCatalog(workspaceRoot: workspaceRoot, checkP4: true)
                } label: {
                    if autoRun.loadingCatalog {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("刷新并核验 P4", systemImage: "arrow.clockwise")
                            .font(.system(size: 11))
                    }
                }
                .controlSize(.small)
                .disabled(autoRun.loadingCatalog)
            }

            if let cat = autoRun.catalog {
                Text(cat.summary)
                    .font(Theme.monoSmall)
                    .foregroundStyle(cat.p4Blocked || cat.pendingCount > 0 ? Color.orange : Color.secondary)
            }

            TextField("按任务组 ID / 名称 / 类型 / 子步骤 ID 或描述搜索…", text: $searchText)
                .textFieldStyle(.roundedBorder)

            HSplitView {
                List(filteredRows, selection: $selectedEntryId) { entry in
                    HStack(spacing: 6) {
                        Text("\(entry.id)")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                            .frame(width: 58, alignment: .leading)
                        Pill(text: entry.kind, color: entry.isTemplate ? .purple : .blue)
                        Text(entry.name.isEmpty ? "（无标题）" : entry.name)
                            .font(.system(size: 11.5))
                            .lineLimit(1)
                        Spacer()
                        Text(entry.version)
                            .font(.system(size: 9.5))
                            .foregroundStyle(entry.version == "一致" ? Color.green : Color.secondary)
                    }
                    .tag(entry.id)
                }
                .listStyle(.inset)
                .frame(minWidth: 320, idealWidth: 360)
                .onChange(of: selectedEntryId) { _, _ in selectedStepId = 0 }

                VStack(alignment: .leading, spacing: 8) {
                    if let entry = selectedEntry {
                        Text("\(entry.id) · \(entry.name)")
                            .font(.system(size: 13, weight: .semibold))
                        Text("共 \(entry.steps.count) 个步骤 · 可选定整组（接取即停）或具体子 ID（到达该步即停）")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)

                        List {
                            HStack {
                                Image(systemName: selectedStepId == 0 ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedStepId == 0 ? Color.accentColor : Color.secondary)
                                Text("整个任务组 \(entry.id)（接取即停）")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { selectedStepId = 0 }

                            ForEach(entry.steps) { st in
                                HStack {
                                    Image(systemName: selectedStepId == st.id ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selectedStepId == st.id ? Color.accentColor : Color.secondary)
                                    Text(st.text)
                                        .font(Theme.monoSmall)
                                        .lineLimit(2)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { selectedStepId = st.id }
                            }
                        }
                        .listStyle(.inset)
                    } else {
                        HIGEmptyState(icon: "arrow.left", title: "在左侧选择任务组", caption: "查看步骤清单并选为自动跑测目标。")
                    }
                }
                .padding(.leading, 8)
                .frame(minWidth: 260)
            }
            .frame(height: 330)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button(selectedStepId > 0 ? "选定子 ID \(selectedStepId)" : "选定任务组") {
                    guard let entry = selectedEntry else { return }
                    onPick(selectedStepId > 0 ? selectedStepId : entry.id)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedEntry == nil || selectedEntry?.isTemplate == true)
            }
        }
        .padding(18)
        .frame(width: 700)
    }
}
