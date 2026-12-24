import Foundation
import SwiftUI

// MARK: - 任务目录（authored-json/*.mission.json + 可选 *ResLlmQuestTemplate.xlsx + 只读 P4 fstat 版本核验）

struct QagmMissionCatalogStep: Identifiable, Hashable, Sendable {
    let id: Int
    let text: String
}

struct QagmMissionCatalogEntry: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let kind: String
    let path: String
    let isTemplate: Bool
    let steps: [QagmMissionCatalogStep]
    var version: String = "未核验"

    func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        let hay = "\(id) \(name) \(kind) \(steps.map(\.text).joined(separator: " "))".lowercased()
        return q.lowercased().split(whereSeparator: { $0.isWhitespace }).allSatisfy { hay.contains($0) }
    }
}

struct QagmMissionCatalogSnapshot: Sendable {
    let clientRoot: String
    let rows: [QagmMissionCatalogEntry]
    let errors: [String]
    let pendingCount: Int
    let headChange: Int
    let headGroups: Int
    let p4Checked: Bool
    let p4Blocked: Bool
    let checkedAt: String

    var groupCount: Int { rows.filter { !$0.isTemplate }.count }

    var summary: String {
        if !p4Checked {
            return "本地任务目录（\(groupCount) 组）" + (errors.first.map { " · P4 核验跳过：\($0)" } ?? "")
        }
        if pendingCount > 0 {
            return "任务版本非最新 · 待同步 \(pendingCount) 个文件 · P4 \(headGroups) 组 · CL \(headChange)"
                + (p4Blocked || !errors.isEmpty ? " · 存在本地改动/阻断" : "")
        }
        if p4Blocked || !errors.isEmpty {
            return "本地任务异常 · \(errors.first ?? "")"
        }
        return "任务表已是最新 · \(groupCount) 组 · CL \(headChange) · \(checkedAt) 核验"
    }

    /// Returns 0 if not found, -1 if ambiguous across multiple groups, or >0 owning group ID.
    func findGroup(for targetId: Int) -> Int {
        var found = 0
        for row in rows where !row.isTemplate {
            if row.id == targetId {
                if found != 0 { return -1 }
                found = row.id
            }
            for st in row.steps where st.id == targetId {
                if found != 0 { return -1 }
                found = row.id
            }
        }
        return found
    }
}

enum QagmMissionCatalogLoader {
    private static let kindNames = [
        "未分类", "主线", "支线", "魔神", "线索", "宗门", "情缘", "渡劫", "问道", "天机", "LLM", "奇遇"
    ]

    private static let p4ScopeRelPaths = [
        "unity/Assets/design/mission_json/authored-json/*.mission.json",
        "unity/Assets/design/mission_json/authored-json/*.mission.json.meta",
        "unity/Assets/design/mission_json/ownership/mission-ownership-manifest.json",
        "dev/design/excel/quest/.../*-authored_ResMainQuest.xlsx",
        "dev/design/excel/quest/.../*-authored_ResQuestStep.xlsx",
        "dev/design/excel/quest/.../*-authored_ResAdventureQuest.xlsx",
        "dev/design/excel/.../*ResLLMQuestTemplate.xlsx",
    ]

    static func load(workspaceRoot: String, checkP4: Bool = true) -> QagmMissionCatalogSnapshot {
        let clientRoot = URL(fileURLWithPath: workspaceRoot).appendingPathComponent("client").standardizedFileURL.path
        let authoredDir = URL(fileURLWithPath: clientRoot)
            .appendingPathComponent("unity/Assets/design/mission_json/authored-json")

        var rows: [QagmMissionCatalogEntry] = []
        var errors: [String] = []
        var seenIds = Set<Int>()

        if let files = try? FileManager.default.contentsOfDirectory(at: authoredDir, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension == "json" && url.lastPathComponent.hasSuffix(".mission.json") {
                do {
                    let data = try Data(contentsOf: url)
                    guard let doc = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let group = doc["group"] as? [String: Any],
                          let stepsRaw = doc["steps"] as? [[String: Any]] else {
                        throw QagmError.message("缺少 group 或 steps")
                    }
                    let mainId = (group["main_id"] as? NSNumber)?.intValue ?? 0
                    guard mainId > 0, seenIds.insert(mainId).inserted else {
                        throw QagmError.message("任务 ID 无效或重复")
                    }
                    let typeIdx = (group["type"] as? NSNumber)?.intValue ?? 0
                    let kind = (typeIdx >= 0 && typeIdx < kindNames.count) ? kindNames[typeIdx] : "类型 \(typeIdx)"
                    let title = group["title"] as? String ?? ""
                    let steps = stepsRaw.compactMap { st -> QagmMissionCatalogStep? in
                        let sid = (st["step_id"] as? NSNumber)?.intValue ?? 0
                        let desc = st["step_desc"] as? String ?? ""
                        guard sid > 0 else { return nil }
                        return QagmMissionCatalogStep(id: sid, text: "\(sid)  \(desc)")
                    }
                    rows.append(QagmMissionCatalogEntry(
                        id: mainId, name: title, kind: kind, path: url.path, isTemplate: false, steps: steps
                    ))
                } catch {
                    errors.append("\(url.lastPathComponent) · \(error.localizedDescription)")
                }
            }
        } else {
            errors.append("未找到 authored-json 目录（\(authoredDir.path)）")
        }

        // Optional: read *ResLlmQuestTemplate.xlsx via /usr/bin/unzip -p + XMLParser (no Excel needed)
        let excelRoot = URL(fileURLWithPath: clientRoot).appendingPathComponent("dev/design/excel")
        if let enumerator = FileManager.default.enumerator(at: excelRoot, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                if name.hasPrefix("~$") { continue }
                if name.lowercased().hasSuffix("resllmquesttemplate.xlsx") {
                    if let tpls = try? readLlmTemplates(xlsxPath: fileURL.path) {
                        rows.append(contentsOf: tpls)
                    }
                }
            }
        }

        rows.sort { a, b in
            if a.isTemplate != b.isTemplate { return !a.isTemplate && b.isTemplate }
            return a.id < b.id
        }

        // Read-only P4 fstat version check (using App bundled arm64 p4 via P4Runtime)
        var pendingCount = 0
        var headChange = 0
        var headGroups = 0
        var p4Checked = false
        var p4Blocked = false
        var checkedAt = ""
        var versionsByPath: [String: String] = [:]

        if checkP4 && FileManager.default.fileExists(atPath: clientRoot) {
            let p4Bin = P4Runtime.resolveBinary()
            let env = P4Runtime.processEnvironment()
            let stdinText = p4ScopeRelPaths.joined(separator: "\n") + "\n"
            let res = Shell.run(
                p4Bin,
                args: ["-C", "utf8", "-ztag", "-Mj", "-vnet.maxwait=8", "-x", "-", "fstat",
                       "-T", "clientFile,depotFile,headRev,haveRev,headChange,headAction,action,unresolved"],
                cwd: clientRoot,
                env: env,
                stdin: stdinText
            )
            if res.ok || !res.stdout.isEmpty {
                var parsedAny = false
                for rawLine in res.stdout.split(separator: "\n") {
                    guard let data = String(rawLine).data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                    if let sev = (obj["severity"] as? NSNumber)?.intValue, sev > 0 {
                        let msg = (obj["data"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if msg.hasSuffix("file(s) up-to-date.") || msg.contains("ResAdventureQuest.xlsx") { continue }
                        continue
                    }
                    guard let cf = obj["clientFile"] as? String, !cf.isEmpty else { continue }
                    parsedAny = true
                    let head = Int(obj["headRev"] as? String ?? "") ?? (obj["headRev"] as? NSNumber)?.intValue ?? 0
                    let have = Int(obj["haveRev"] as? String ?? "") ?? (obj["haveRev"] as? NSNumber)?.intValue ?? 0
                    let hc = Int(obj["headChange"] as? String ?? "") ?? (obj["headChange"] as? NSNumber)?.intValue ?? 0
                    let hAct = obj["headAction"] as? String ?? ""
                    let removed = hAct.hasSuffix("delete")
                    headChange = max(headChange, hc)
                    if obj["action"] != nil || obj["unresolved"] != nil {
                        p4Blocked = true
                        errors.append("存在已签出或未解决冲突：\((cf as NSString).lastPathComponent)")
                    }
                    if removed && have == 0 { continue }
                    let pending = removed || (have != head)
                    if cf.lowercased().hasSuffix(".mission.json") && !removed { headGroups += 1 }
                    versionsByPath[URL(fileURLWithPath: cf).standardizedFileURL.path] = removed ? "新版已删" : (pending ? "有更新" : "一致")
                    if pending { pendingCount += 1 }
                }
                if parsedAny {
                    p4Checked = true
                    let df = DateFormatter(); df.dateFormat = "HH:mm"
                    checkedAt = df.string(from: Date())
                    for idx in rows.indices {
                        let std = URL(fileURLWithPath: rows[idx].path).standardizedFileURL.path
                        rows[idx].version = versionsByPath[std] ?? "仅本地"
                    }
                }
            }
        }

        return QagmMissionCatalogSnapshot(
            clientRoot: clientRoot,
            rows: rows,
            errors: errors,
            pendingCount: pendingCount,
            headChange: headChange,
            headGroups: headGroups,
            p4Checked: p4Checked,
            p4Blocked: p4Blocked,
            checkedAt: checkedAt
        )
    }

    private final class SharedStringsDelegate: NSObject, XMLParserDelegate {
        var strings: [String] = []
        var inSi = false
        var buf = ""
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
            if name == "si" { inSi = true; buf = "" }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inSi { buf += string }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
            if name == "si" { strings.append(buf); inSi = false; buf = "" }
        }
    }

    private final class SheetRowsDelegate: NSObject, XMLParserDelegate {
        let sharedStrings: [String]
        var fields: [String: String] = [:]
        var templates: [Int: (String, [QagmMissionCatalogStep])] = [:]
        var curRow = 0
        var curRowVals: [String: String] = [:]
        var curCol = ""
        var curType = ""
        var inCell = false
        var cellBuf = ""

        init(sharedStrings: [String]) { self.sharedStrings = sharedStrings }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
            if name == "row" {
                curRow = Int(attributes["r"] ?? "0") ?? 0
                curRowVals = [:]
            } else if name == "c", (curRow == 4 || curRow >= 9) {
                let ref = attributes["r"] ?? ""
                curCol = String(ref.prefix(while: { $0.isLetter }))
                curType = attributes["t"] ?? ""
                inCell = true
                cellBuf = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inCell { cellBuf += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
            if name == "c" && inCell {
                var val = cellBuf
                if curType == "s", let idx = Int(val), idx >= 0, idx < sharedStrings.count {
                    val = sharedStrings[idx]
                }
                if curRow == 4 {
                    fields[curCol] = val
                } else if let fieldName = fields[curCol] {
                    curRowVals[fieldName] = val
                }
                inCell = false
                cellBuf = ""
            } else if name == "row", curRow >= 9 {
                if let idStr = curRowVals["main_tid"], let id = Int(idStr), id > 0 {
                    let stepStr = curRowVals["step_tid"] ?? ""
                    let brief = curRowVals["param_brief"] ?? ""
                    let stepId = Int(stepStr) ?? 0
                    var entry = templates[id] ?? (brief.isEmpty ? "动态任务模板 \(id)" : brief, [])
                    entry.1.append(QagmMissionCatalogStep(id: stepId, text: "\(stepStr)  \(brief)"))
                    templates[id] = entry
                }
            }
        }
    }

    private static func readLlmTemplates(xlsxPath: String) throws -> [QagmMissionCatalogEntry] {
        func extractEntry(_ entry: String) -> Data? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            p.arguments = ["-p", xlsxPath, entry]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return nil }
            let d = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return p.terminationStatus == 0 && !d.isEmpty ? d : nil
        }

        var shared: [String] = []
        if let ssData = extractEntry("xl/sharedStrings.xml") {
            let d = SharedStringsDelegate()
            let p = XMLParser(data: ssData); p.shouldResolveExternalEntities = false; p.delegate = d
            _ = p.parse()
            shared = d.strings
        }
        guard let sheetData = extractEntry("xl/worksheets/sheet1.xml") else { return [] }
        let sd = SheetRowsDelegate(sharedStrings: shared)
        let p = XMLParser(data: sheetData); p.shouldResolveExternalEntities = false; p.delegate = sd
        guard p.parse() else { return [] }

        return sd.templates.map { id, info in
            QagmMissionCatalogEntry(id: id, name: info.0, kind: "动态模板", path: xlsxPath, isTemplate: true, steps: info.1)
        }
    }
}

// MARK: - 任务自动跑测断点 & 状态机（完整移植 MissionAutoRun.cs.txt#2 · CL 252585）

struct QagmMissionCheckpoint: Codable, Equatable, Sendable {
    var version: Int = 2
    var goal: Int
    var goalStep: Int
    var group: Int
    var step: Int
    var address: String
    var role: String
    var name: String
    var skip: Bool

    var targetId: Int { goalStep > 0 ? goalStep : goal }
    var targetText: String { goalStep > 0 ? "子 ID \(goalStep)" : "\(goal)" }
    var describe: String { "\(name) · 任务 \(group) / 步骤 \(step) → \(targetText)" }
}

@MainActor
final class QagmMissionAutoRunController: ObservableObject {
    @Published var goalInput: String = ""
    @Published var skipCutscene: Bool = false
    @Published var delaySeconds: Int = 5 {
        didSet {
            let clamped = max(0, min(30, delaySeconds))
            if clamped != delaySeconds { delaySeconds = clamped; return }
            UserDefaults.standard.set(clamped, forKey: "xyy.qagm.missionAutoDelay")
        }
    }
    @Published var isRunning: Bool = false
    @Published var savedCheckpoint: QagmMissionCheckpoint? = nil
    @Published var statusText: String = "组 ID 接取即停，子 ID 到达该步即停"
    @Published var statusIsWarning: Bool = false
    @Published var catalog: QagmMissionCatalogSnapshot? = nil
    @Published var loadingCatalog: Bool = false

    private static let checkpointURL: URL = AppPaths.supportDir
        .appendingPathComponent("qagm", isDirectory: true)
        .appendingPathComponent("mission_autorun_v2.json")

    // Active run ephemeral state (discarded on pause/end)
    private var runTask: Task<Void, Never>? = nil
    private var plan: QagmMissionCheckpoint? = nil
    private var boot: String? = nil
    private var rid: String = ""
    private var lastCs: String? = nil
    private var posted: Bool = false
    private var accepted: Bool = false
    private var unknownReceipt: Bool = false
    private var lookupUnknown: Bool = false
    private var confirmTarget: Bool = false
    private var since: Date = Date()
    private var waitingFrom: Date? = nil
    private var eventAfter: Int64 = 0
    private var links = Set<Int>()
    private var sentKeys = Set<String>()
    private var waitingForKey: String? = nil
    private var waitingMapId: Int = 0
    private var delayStart: Date? = nil
    private var runToken: Int = 0

    init() {
        let savedDelay = UserDefaults.standard.object(forKey: "xyy.qagm.missionAutoDelay") as? Int
        if let savedDelay { self.delaySeconds = max(0, min(30, savedDelay)) }
        loadCheckpoint()
    }

    func loadCatalog(workspaceRoot: String, checkP4: Bool = true) {
        guard !loadingCatalog, !workspaceRoot.isEmpty else { return }
        loadingCatalog = true
        Task.detached(priority: .userInitiated) {
            let snap = QagmMissionCatalogLoader.load(workspaceRoot: workspaceRoot, checkP4: checkP4)
            await MainActor.run {
                self.catalog = snap
                self.loadingCatalog = false
            }
        }
    }

    private func loadCheckpoint() {
        guard let data = try? Data(contentsOf: Self.checkpointURL),
              let cp = try? JSONDecoder().decode(QagmMissionCheckpoint.self, from: data),
              cp.goal > 0, cp.group > 0, !cp.address.isEmpty, !cp.role.isEmpty else { return }
        savedCheckpoint = cp
        goalInput = "\(cp.targetId)"
        skipCutscene = cp.skip
        statusText = "待续跑 · \(cp.describe)"
        statusIsWarning = false
    }

    private func persistCheckpoint(_ cp: QagmMissionCheckpoint) throws {
        let dir = Self.checkpointURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(cp)
        try data.write(to: Self.checkpointURL, options: .atomic)
        savedCheckpoint = cp
    }

    func clearCheckpoint(message: String = "已结束并清除断点") {
        pause(reason: message, store: nil, silent: true)
        try? FileManager.default.removeItem(at: Self.checkpointURL)
        savedCheckpoint = nil
        statusText = message
        statusIsWarning = false
    }

    /// DFS reachability guard over `ns` / `nf` step transition graph (aligned with CL 252585).
    static func checkStepGoal(detail: QagmMissionDetailResponse, goalStep: Int) -> String? {
        guard let target = detail.steps.first(where: { $0.tid == goalStep }) else {
            return "游戏中找不到该子 ID（\(goalStep)），请核对任务表与游戏包版本。"
        }
        if target.sc >= 3 || detail.gst == "succ" || detail.gst == "fail" {
            return "目标步骤或所在任务组已结束，请核对当前进度。"
        }
        if detail.gst == "none" { return nil }
        if detail.gst != "ongoing" { return "请先核对目标任务状态。" }
        if detail.cur == goalStep || target.isCur || target.sc == 2 {
            return "已检测到目标步骤，请核对游戏进度。"
        }
        var seen = Set<Int>()
        var stack = [detail.cur]
        while let id = stack.popLast() {
            if id == goalStep { return nil }
            if id <= 0 || !seen.insert(id).inserted { continue }
            guard let node = detail.steps.first(where: { $0.tid == id }) else { continue }
            if node.ns > 0 { stack.append(node.ns) }
            if node.nf > 0 { stack.append(node.nf) }
        }
        return "从当前步骤无法到达该子 ID（\(goalStep)），可能已错过或在其他分支。"
    }

    func start(store: QagmStore, selectedMission: QagmMissionListItem?) {
        guard !isRunning else { return }
        if store.missionPaused {
            statusText = "请先恢复顶部的实时轮询"
            statusIsWarning = true
            return
        }
        guard let rawGoal = Int(goalInput.trimmingCharacters(in: .whitespacesAndNewlines)), rawGoal > 0 else {
            statusText = "请输入有效的目标任务组 ID 或子 ID"
            statusIsWarning = true
            return
        }

        let addr = QagmBridgeClient.normalizeBaseURL(store.bridgeURL)
        var newPlan: QagmMissionCheckpoint

        if let cp = savedCheckpoint {
            newPlan = cp
            newPlan.address = addr
            newPlan.skip = skipCutscene
            lookupUnknown = false
        } else {
            guard let sel = selectedMission, sel.k == "o", sel.gid > 0 else {
                statusText = "请先在左侧选中一个进行中的任务组"
                statusIsWarning = true
                return
            }
            let resolvedGroup = catalog?.findGroup(for: rawGoal) ?? 0
            if resolvedGroup < 0 {
                statusText = "该 ID 对应多个任务，请核对任务表"
                statusIsWarning = true
                return
            }
            let goalGroup = resolvedGroup > 0 ? resolvedGroup : rawGoal
            let goalStep = (resolvedGroup > 0 && resolvedGroup != rawGoal) ? rawGoal : 0
            newPlan = QagmMissionCheckpoint(
                goal: goalGroup,
                goalStep: goalStep,
                group: sel.gid,
                step: sel.step,
                address: addr,
                role: "",
                name: "",
                skip: skipCutscene
            )
            lookupUnknown = (resolvedGroup == 0)
        }

        // Reset ephemeral state
        plan = newPlan
        boot = nil
        rid = ""
        lastCs = nil
        posted = false
        accepted = false
        unknownReceipt = false
        confirmTarget = false
        since = Date()
        waitingFrom = nil
        eventAfter = 0
        links.removeAll()
        sentKeys.removeAll()
        waitingForKey = nil
        waitingMapId = 0
        delayStart = nil
        runToken &+= 1
        let myToken = runToken

        isRunning = true
        goalInput = "\(newPlan.targetId)"
        statusText = "正在核对角色和任务进度…"
        statusIsWarning = false

        runTask?.cancel()
        runTask = Task { [weak self, weak store] in
            while !Task.isCancelled {
                guard let self, let store, self.isRunning, self.runToken == myToken else { break }
                await self.stepLoopTick(store: store, token: myToken)
                try? await Task.sleep(for: .milliseconds(700))
            }
        }
    }

    func pause(reason: String, store: QagmStore?, silent: Bool = false) {
        let wasRunning = isRunning
        let shouldStopOwned = posted && accepted && !unknownReceipt
        let capturedPlan = plan
        let capturedBoot = boot
        let capturedRid = rid

        runToken &+= 1
        runTask?.cancel()
        runTask = nil
        isRunning = false
        posted = false
        accepted = false

        guard wasRunning else { return }
        statusText = "已暂停 · \(reason)"
        statusIsWarning = true
        if !silent, let store {
            store.appendLog(kind: "mission", ok: false, command: capturedPlan?.describe ?? "自动跑测", message: reason)
        }

        // Stop ONLY the step initiated by this session & still owned by QAGM
        if shouldStopOwned, let store, let cp = capturedPlan, let b = capturedBoot {
            Task {
                if let rc = try? await store.bridge.getMissionRc(baseURL: cp.address, after: 0),
                   rc.boot == b, rc.owner == "QAGM", rc.mode == "step", rc.rid == capturedRid,
                   rc.step == cp.step, rc.gid == cp.group, rc.state == "running",
                   let st = try? await store.bridge.getStatus(baseURL: cp.address, probe: false),
                   st.isConnected, st.roleRid == cp.role, st.roleName == cp.name {
                    _ = try? await store.bridge.stopMissionRc(baseURL: cp.address)
                }
            }
        }
    }

    private func waitForLoadDelay(item: QagmMissionListItem?, mapId: Int, cutscene: String?) -> Bool {
        guard delaySeconds > 0 else { return false }
        let key = (item.map { "\($0.gid)/\($0.rid)/\($0.step)" } ?? "-") + (cutscene.map { "/cs/\($0)" } ?? "/step")
        if waitingForKey != key || waitingMapId != mapId || delayStart == nil {
            waitingForKey = key
            waitingMapId = mapId
            delayStart = Date()
        }
        let elapsed = Int(Date().timeIntervalSince(delayStart ?? Date()))
        let left = delaySeconds - elapsed
        if left <= 0 {
            waitingForKey = nil
            delayStart = nil
            return false
        }
        statusText = (cutscene == nil ? "等待加载 " : "跳过剧情前等待 ") + "\(left) 秒"
        statusIsWarning = false
        return true
    }

    private func owns(_ rc: QagmMissionRcResponse, plan: QagmMissionCheckpoint) -> Bool {
        guard let boot else { return false }
        return rc.boot == boot && rc.owner == "QAGM" && rc.mode == "step"
            && rc.rid == rid && rc.step == plan.step && rc.gid == plan.group
    }

    private func stepLoopTick(store: QagmStore, token: Int) async {
        guard isRunning, runToken == token, var curPlan = plan else { return }
        if store.missionPaused || QagmBridgeClient.normalizeBaseURL(store.bridgeURL) != curPlan.address {
            pause(reason: "轮询已暂停或客户端地址变化", store: store)
            return
        }

        let bridge = store.bridge
        let addr = curPlan.address

        guard let status = try? await bridge.getStatus(baseURL: addr, probe: false),
              status.isConnected, !status.roleName.isEmpty, !status.roleRid.isEmpty, status.roleRid != "0" else {
            pause(reason: "请先登录角色并连接服务器。", store: store)
            return
        }

        if curPlan.role.isEmpty {
            curPlan.role = status.roleRid
            curPlan.name = status.roleName
            plan = curPlan
        } else if curPlan.role != status.roleRid || curPlan.name != status.roleName {
            pause(reason: "角色已切换，请回到原角色再续跑。", store: store)
            return
        }

        guard let listResp = try? await bridge.getMissionList(baseURL: addr, sig: ""),
              listResp.ok, listResp.inGame else {
            pause(reason: "任务数据未就绪，请回到游戏后续跑。", store: store)
            return
        }

        guard let evResp = try? await bridge.getMissionEvents(baseURL: addr, after: eventAfter), evResp.ok,
              let rcResp = try? await bridge.getMissionRc(baseURL: addr, after: 0), rcResp.ok else {
            pause(reason: "任务事件或真实完成接口不可用。", store: store)
            return
        }
        let csResp = try? await bridge.getMissionCs(baseURL: addr)

        let sessionBoot = evResp.boot
        if sessionBoot.isEmpty || sessionBoot != rcResp.boot || (boot != nil && boot != sessionBoot) {
            pause(reason: "客户端已重启或会话变化，请确认角色和任务。", store: store)
            return
        }

        let isFirst = (boot == nil)
        if isFirst {
            // Fetch goal detail (with optional unknown sub-ID probe goal/100)
            var goalDetail = try? await bridge.getMissionDetail(baseURL: addr, gid: curPlan.goal, rid: "0")
            if lookupUnknown && curPlan.goalStep == 0 && curPlan.goal >= 100 {
                if goalDetail == nil || !goalDetail!.ok || goalDetail!.steps.isEmpty {
                    if let probed = try? await bridge.getMissionDetail(baseURL: addr, gid: curPlan.goal / 100, rid: "0"),
                       probed.ok, probed.steps.contains(where: { $0.tid == curPlan.goal }) {
                        curPlan.goalStep = curPlan.goal
                        curPlan.goal = probed.gid
                        plan = curPlan
                        goalDetail = probed
                    }
                }
            }
            lookupUnknown = false

            guard let gd = goalDetail, gd.ok, !gd.steps.isEmpty else {
                pause(reason: "游戏中找不到目标，请核对任务组 ID 或子 ID。", store: store)
                return
            }

            if curPlan.goalStep > 0 {
                if gd.gst == "ongoing" && gd.cur == curPlan.goalStep {
                    clearCheckpoint(message: "已到达目标子 ID \(curPlan.goalStep)，保留本步")
                    return
                }
                if let issue = Self.checkStepGoal(detail: gd, goalStep: curPlan.goalStep) {
                    pause(reason: issue, store: store)
                    return
                }
            } else if gd.gst == "ongoing" || gd.gst == "succ" {
                clearCheckpoint(message: "已到达目标任务 \(curPlan.goal)，停止推进")
                return
            } else if gd.gst != "none" {
                pause(reason: "请先核对目标任务状态。", store: store)
                return
            }

            boot = sessionBoot
            eventAfter = evResp.last
            since = Date()
        }

        // Scan active mission list
        var currentItem: QagmMissionListItem? = nil
        var completed = false
        var failed = false
        var targetActive = false
        var targetChanged = false

        for item in listResp.items {
            if item.gid == curPlan.goal && curPlan.goalStep > 0 {
                if item.k == "o" && item.step == curPlan.goalStep {
                    clearCheckpoint(message: "已到达目标子 ID \(curPlan.goalStep)，保留本步")
                    store.appendLog(kind: "mission", ok: true, command: curPlan.targetText, message: "自动结束：已到达目标子 ID")
                    return
                }
                if item.k == "o" { targetActive = true }
                else if item.k == "s" || item.k == "f" {
                    pause(reason: "目标任务组已结束，未停在指定子 ID，请核对进度。", store: store)
                    return
                }
            } else if item.gid == curPlan.goal {
                let msg = item.k == "o" ? "已接取目标任务，留在当前步骤" : (item.k == "s" ? "目标任务已完成，停止推进" : "目标任务已失败，停止推进")
                clearCheckpoint(message: "\(msg) · \(curPlan.targetId)")
                store.appendLog(kind: "mission", ok: true, command: curPlan.targetText, message: msg)
                return
            }
            if item.gid == curPlan.group {
                if item.k == "o" {
                    if currentItem != nil {
                        pause(reason: "同一任务有多个实例，请手动确认。", store: store)
                        return
                    }
                    currentItem = item
                }
                if item.k == "s" { completed = true }
                if item.k == "f" { failed = true }
            }
        }

        // Scan mission events
        for ev in evResp.items where ev.seq > eventAfter {
            if ev.kind == "sync" {
                pause(reason: "游戏重新同步了任务，请核对后续跑。", store: store)
                return
            }
            if ev.gid == curPlan.goal && curPlan.goalStep > 0 && (ev.kind == "step" || ev.kind == "accept") && ev.step == curPlan.goalStep {
                targetChanged = true
            }
            if ev.kind == "accept" && ev.gid == curPlan.goal && curPlan.goalStep == 0 {
                clearCheckpoint(message: "已接取目标任务 \(curPlan.goal)，停止推进")
                return
            }
            if ev.kind == "link" && ev.gid == curPlan.group && ev.to > 0 {
                links.insert(ev.to)
            }
        }
        eventAfter = max(eventAfter, evResp.last)

        if confirmTarget {
            pause(reason: "目标子 ID 状态已变化，未能确认停在该步，请核对进度。", store: store)
            return
        }
        if targetChanged {
            confirmTarget = true
            statusText = "正在确认目标步骤…"
            return
        }
        if targetActive && currentItem != nil && curPlan.group != curPlan.goal {
            pause(reason: "目标任务组已接取，请选中该组跑到指定子 ID。", store: store)
            return
        }
        if !rcResp.env {
            pause(reason: "无法执行：\(rcResp.envErr.isEmpty ? "请检查联机状态" : rcResp.envErr)", store: store)
            return
        }
        if rcResp.state == "running" && (!posted || !owns(rcResp, plan: curPlan)) {
            pause(reason: "已有其他操作正在执行，请等其结束。", store: store)
            return
        }
        if posted {
            if !owns(rcResp, plan: curPlan) {
                pause(reason: "执行结果已变化，无法确认上一步进度。", store: store)
                return
            }
            if rcResp.state == "stopped" {
                pause(reason: rcResp.status.isEmpty ? "当前步骤需要手动处理。" : rcResp.status, store: store)
                return
            }
            if rcResp.state != "running" && rcResp.state != "finished" {
                pause(reason: "上一步结果不可用，请核对游戏进度。", store: store)
                return
            }
        }
        if currentItem == nil && isFirst && !failed {
            pause(reason: "原断点任务 \(curPlan.group) 不在进行中，请在左侧选中要继续的任务组后再开始。", store: store)
            return
        }
        if isFirst, let cur = currentItem {
            curPlan.step = cur.step
            plan = curPlan
        }
        if currentItem == nil && failed {
            pause(reason: "当前任务已失败，请先处理失败状态。", store: store)
            return
        }

        // 120s per-step timeout guard
        let elapsed = Date().timeIntervalSince(since)
        if elapsed >= 120 && (waitingForKey == nil || elapsed >= 120 + Double(delaySeconds) + 1.0) {
            pause(reason: "该步已等待 120 秒，请手动检查进度。", store: store)
            return
        }

        // Cutscene handling
        if let cs = csResp, cs.ok, cs.playing {
            statusText = "等待剧情结束：\(cs.names)"
            if curPlan.skip && cs.skippable && lastCs != cs.names && (currentItem != nil || posted) {
                if waitForLoadDelay(item: currentItem, mapId: status.mapId, cutscene: cs.names) { return }
                lastCs = cs.names
                await dispatchVerified(action: "skip", plan: curPlan, bridge: bridge, store: store, token: token)
                return
            }
            waitingForKey = nil
            return
        }
        lastCs = nil

        if rcResp.state == "running" {
            waitingForKey = nil
            statusText = "\(curPlan.group) → \(curPlan.targetText) · 正在完成本步"
            return
        }

        // Follow unique tracked successor after 5.5s observation window
        guard let cur = currentItem else {
            waitingForKey = nil
            if waitingFrom == nil { waitingFrom = Date() }
            let waited = Date().timeIntervalSince(waitingFrom ?? Date())
            statusText = "等待游戏接取后续任务（\(Int(waited))s）…"
            if waited < 5.5 { return }
            if links.count > 1 {
                pause(reason: "出现多个承接任务，请选中要走的分支后续跑。", store: store)
                return
            }
            if completed && links.count == 1,
               let next = listResp.items.first(where: { $0.k == "o" && links.contains($0.gid) && $0.trk }) {
                curPlan.group = next.gid
                curPlan.step = next.step
                plan = curPlan
                posted = false
                accepted = false
                waitingFrom = nil
                since = Date()
                links.removeAll()
                try? persistCheckpoint(curPlan)
                statusText = "已跟随承接任务 \(next.gid)"
                return
            }
            if waited >= 12.0 {
                pause(reason: "未确认唯一的追踪任务，请手动接取或选择下一任务。", store: store)
            }
            return
        }

        waitingFrom = nil
        if cur.c == "llm" || cur.step <= 0 || cur.rid.isEmpty || cur.rid == "0" {
            pause(reason: "当前任务没有可执行的普通步骤，请手动推进。", store: store)
            return
        }
        if posted && curPlan.step == cur.step && rid == cur.rid {
            waitingForKey = nil
            statusText = "等待服务器更新步骤…"
            return
        }
        let stepKey = "\(cur.rid)/\(cur.step)"
        if sentKeys.contains(stepKey) || sentKeys.count >= 300 {
            pause(reason: "检测到重复步骤或已连续执行 300 步，请核对进度。", store: store)
            return
        }
        if waitForLoadDelay(item: cur, mapId: status.mapId, cutscene: nil) { return }

        sentKeys.insert(stepKey)
        curPlan.step = cur.step
        plan = curPlan
        rid = cur.rid
        posted = true
        accepted = false
        since = Date()
        do {
            try persistCheckpoint(curPlan)
        } catch {
            pause(reason: "无法写入本机断点：\(error.localizedDescription)", store: store)
            return
        }
        statusText = "\(curPlan.group) → \(curPlan.targetText) · 核对并触发 Step \(cur.step)"
        await dispatchVerified(action: "step", plan: curPlan, bridge: bridge, store: store, token: token)
    }

    /// Live double-verification right before sending POST /mission/rc/start or /mission/cs/skip.
    private func dispatchVerified(action: String, plan curPlan: QagmMissionCheckpoint, bridge: QagmBridgeClient, store: QagmStore, token: Int) async {
        guard isRunning, runToken == token else { return }
        let addr = curPlan.address

        do {
            let target = try await bridge.getMissionDetail(baseURL: addr, gid: curPlan.goal, rid: "0")
            let inside = curPlan.goalStep > 0 && curPlan.group == curPlan.goal
            if curPlan.goalStep > 0 && target.ok && target.gid == curPlan.goal && target.gst == "ongoing" && target.cur == curPlan.goalStep {
                confirmTarget = true
                return
            }
            guard target.ok && target.gid == curPlan.goal && target.gst == (inside ? "ongoing" : "none") else {
                pause(reason: "目标任务状态已变化，请确认进度。", store: store)
                return
            }
            if curPlan.goalStep > 0, let issue = Self.checkStepGoal(detail: target, goalStep: curPlan.goalStep) {
                pause(reason: issue, store: store)
                return
            }
            if action == "step" {
                let det = inside ? target : (try await bridge.getMissionDetail(baseURL: addr, gid: curPlan.group, rid: "0"))
                guard det.ok && det.gst == "ongoing" && det.curRid == rid && det.cur == curPlan.step else {
                    pause(reason: "步骤已经变化，请确认最新进度后续跑。", store: store)
                    return
                }
            }
            let rc = try await bridge.getMissionRc(baseURL: addr, after: 0)
            let st = try await bridge.getStatus(baseURL: addr, probe: false)
            guard rc.boot == boot, rc.env, st.isConnected, st.roleRid == curPlan.role, st.roleName == curPlan.name,
                  !(rc.state == "running" && (action == "step" || !owns(rc, plan: curPlan))) else {
                pause(reason: "角色、连接或执行状态变化，已取消本次操作。", store: store)
                return
            }
            if delaySeconds > 0 && waitingMapId > 0 && st.mapId != waitingMapId {
                pause(reason: "发送前地图发生变化，请等加载结束后续跑。", store: store)
                return
            }
            if action == "skip" && delaySeconds > 0 {
                let cs = try await bridge.getMissionCs(baseURL: addr)
                guard cs.ok && cs.playing && cs.skippable && cs.names == lastCs else {
                    lastCs = nil
                    return
                }
            }
            guard isRunning, runToken == token else { return }

            let resp: QagmGmResponse
            do {
                if action == "skip" {
                    resp = try await bridge.skipMissionCs(baseURL: addr)
                } else {
                    resp = try await bridge.startMissionRc(baseURL: addr, rid: rid, step: curPlan.step, mode: "step", index: -1)
                    accepted = true
                }
            } catch {
                unknownReceipt = true
                pause(reason: "未收到明确回执，当前动作可能仍在执行。请先核对游戏进度，工具不会自动重试。", store: store)
                return
            }

            if resp.ok {
                store.appendLog(kind: "mission", ok: true, command: action == "skip" ? "自动跳过剧情" : "自动完成本步", message: curPlan.describe)
            } else {
                pause(reason: resp.effectiveError, store: store)
            }
        } catch {
            pause(reason: "核验失败：\(error.localizedDescription)", store: store)
        }
    }
}
