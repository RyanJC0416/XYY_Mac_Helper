import Foundation
import SwiftUI

// MARK: - QAGM 中文同义词 + 子序列打分搜索引擎（对齐 ServerGmCatalogPage.cs.txt QagmSearch）

struct QagmSearch: Sendable {
    private static let synonymGroups: [[String]] = [
        ["暂停", "停止", "停下", "中止"],
        ["恢复", "继续"],
        ["开启", "打开", "启用"],
        ["关闭", "禁用", "停用"],
        ["查看", "查询", "查找"],
        ["创建", "生成", "新建"],
        ["删除", "移除"],
    ]

    let query: String
    private let terms: [[String]]
    private let minimumLength: Int

    init(_ rawQuery: String, minimumLength: Int = 3) {
        self.query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        self.minimumLength = minimumLength
        self.terms = Self.buildTerms(self.query)
    }

    var isEmpty: Bool { terms.isEmpty }

    func isExact(_ text: String) -> Bool {
        text.caseInsensitiveCompare(query) == .orderedSame
    }

    func rank<T>(_ items: [T], score: (T) -> Int) -> [T] {
        guard !isEmpty else { return items }
        var scored: [(Int, T)] = []
        scored.reserveCapacity(items.count)
        for item in items {
            let s = score(item)
            if s >= 0 { scored.append((s, item)) }
        }
        scored.sort { $0.0 > $1.0 }
        return scored.map(\.1)
    }

    func score(fields: [String], context: [String] = []) -> Int {
        guard !isEmpty else { return 0 }
        for f in fields where isExact(f) {
            return Int.max - 1
        }
        var total = 0
        for variants in terms {
            guard let primary = variants.first else { continue }
            var best = scoreTerm(fields: fields, context: context, term: primary)
            if variants.count > 1 {
                for alt in variants.dropFirst() {
                    best = max(best, scoreTerm(fields: fields, context: context, term: alt) * 2 / 5)
                }
            }
            if best == 0 { return -1 }
            total += best
        }
        if terms.count > 1 {
            total += scoreTerm(fields: fields, context: context, term: query)
        }
        return total
    }

    private func scoreTerm(fields: [String], context: [String], term: String) -> Int {
        var best = 0
        for f in fields { best = max(best, textScore(text: f, word: term)) }
        for c in context { best = max(best, textScore(text: c, word: term) / 2) }
        return best
    }

    private func textScore(text: String, word: String) -> Int {
        guard !text.isEmpty, !word.isEmpty else { return 0 }
        let lowText = text.lowercased()
        let lowWord = word.lowercased()
        if let range = lowText.range(of: lowWord) {
            let idx = lowText.distance(from: lowText.startIndex, to: range.lowerBound)
            if idx == 0 { return lowText.count == lowWord.count ? 120 : 90 }
            return 65 - min(idx, 15)
        }
        let chars = Array(word)
        let shortChinese = chars.count == 2
            && Self.isCJK(chars[0])
            && Self.isCJK(chars[1])
        let gap = Self.subsequenceGap(text: Array(lowText), word: Array(lowWord), minLen: shortChinese ? 2 : minimumLength)
        if gap < 0 || (shortChinese && gap > 5) { return 0 }
        return 30 - min(gap, 20)
    }

    private static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value else { return false }
        return v >= 0x3400 && v <= 0x9FFF
    }

    private static func subsequenceGap(text: [Character], word: [Character], minLen: Int) -> Int {
        guard word.count >= minLen, word.count <= text.count else { return -1 }
        var matched = 0
        var start = 0
        for i in 0..<text.count {
            if text[i] != word[matched] { continue }
            if matched == 0 { start = i }
            matched += 1
            if matched == word.count {
                return (i - start + 1) - word.count
            }
        }
        return -1
    }

    private static func buildTerms(_ query: String) -> [[String]] {
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return words.map { word in
            var variants = [word]
            for group in synonymGroups {
                for term in group where word.contains(term) {
                    for syn in group where syn != term {
                        let replaced = word.replacingOccurrences(of: term, with: syn)
                        if !variants.contains(replaced) { variants.append(replaced) }
                    }
                }
            }
            return variants
        }
    }
}

// MARK: - GM Catalog Models (qagm_commands.json schema_version == 1)

struct QagmCatalogOption: Identifiable, Hashable, Sendable {
    let key: String
    let label: String
    var id: String { key }
    var display: String { label.isEmpty || label == key ? key : "\(key) · \(label)" }
}

struct QagmCatalogParamSource: Sendable, Hashable {
    let kind: String               // "tid" | "rid" | ""
    let table: String
    let additionalTables: [String]
    let scopeParam: String
    let selectorParam: String
    let selectorCases: [String: String]
    let maxCount: Int

    var isTid: Bool { kind == "tid" }
    var isRid: Bool { kind == "rid" }
}

struct QagmCatalogParam: Identifiable, Sendable, Hashable {
    let index: Int
    let name: String
    let type: String               // int32, uint32, int64, uint64, float, double, bool, text
    let elementType: String
    let label: String
    let optional: Bool
    let rawTail: Bool
    let spread: Bool
    let options: [QagmCatalogOption]
    let source: QagmCatalogParamSource?
    var id: Int { index }

    var displayLabel: String { label.isEmpty ? name : label }
}

struct QagmCatalogCommand: Identifiable, Sendable, Hashable {
    let name: String
    let aliases: [String]
    let service: String
    let visibility: String         // public | private
    let title: String
    let category: String
    let description: String
    let notes: String
    let parameters: [QagmCatalogParam]?   // nil == raw free-form tail argument
    var id: String { name }

    var isPrivate: Bool { visibility == "private" }

    var displayLabel: String {
        let base = title.isEmpty ? name : "\(title) · \(name)"
        let pref = isPrivate ? "[内部] " : ""
        let suffix = aliases.isEmpty ? "" : " (\(aliases.joined(separator: ", ")))"
        return pref + base + suffix
    }

    var searchFields: [String] {
        var f = [name] + aliases
        if !title.isEmpty { f.append(title) }
        return f
    }

    var searchContext: [String] {
        [category, description, notes, service].filter { !$0.isEmpty }
    }
}

struct QagmTidTableFilter: Sendable, Hashable {
    let field: String
    let value: String
    let nonzero: Bool
}

struct QagmTidLabelFrom: Sendable, Hashable {
    let field: String
    let tables: [String]
}

struct QagmTidTableSpec: Sendable, Hashable {
    let name: String
    let file: String
    let idField: String
    let labelField: String
    let scopeField: String
    let skipId: String
    let filter: QagmTidTableFilter?
    let labelFrom: QagmTidLabelFrom?
}

struct QagmBattleAttribute: Identifiable, Hashable, Sendable {
    let id: Int
    let label: String
    var display: String { "\(id)   \(label)" }
}

struct QagmCatalogChoice: Identifiable, Hashable, Sendable {
    let value: String
    let label: String
    var id: String { value }
}

struct QagmRidSnapshot: Sendable {
    let sceneKey: String
    let choices: [QagmCatalogChoice]
}

// MARK: - TID Merge XML Streaming Reader (Zero external deps)

enum QagmTidXmlReader {
    private static let colorTagRegex = try! NSRegularExpression(pattern: "</?color[^>]*>", options: [.caseInsensitive])

    private final class RowParserDelegate: NSObject, XMLParserDelegate {
        let idField: String
        let labelField: String
        let scopeField: String
        let scope: String
        let skipId: String
        let filter: QagmTidTableFilter?
        var depth = 0
        var rows: [(String, String)] = []

        init(idField: String, labelField: String, scopeField: String, scope: String, skipId: String, filter: QagmTidTableFilter?) {
            self.idField = idField
            self.labelField = labelField
            self.scopeField = scopeField
            self.scope = scope
            self.skipId = skipId
            self.filter = filter
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if depth == 1 && elementName == "row" {
                var passed = true
                if let f = filter {
                    let val = attributeDict[f.field] ?? ""
                    if f.nonzero {
                        passed = !val.isEmpty && val != "0"
                    } else {
                        passed = (val == f.value)
                    }
                }
                if passed && !scope.isEmpty && !scopeField.isEmpty {
                    passed = (attributeDict[scopeField] == scope)
                }
                if passed, let rawId = attributeDict[idField], !rawId.isEmpty {
                    if skipId.isEmpty || rawId != skipId {
                        rows.append((rawId, attributeDict[labelField] ?? ""))
                    }
                }
            }
            depth += 1
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            depth = max(0, depth - 1)
        }
    }

    private static func readRows(root: String, spec: QagmTidTableSpec, labelField: String, scope: String) throws -> [(String, String)] {
        guard spec.file.range(of: #"^[A-Za-z0-9_]+_all\.xml$"#, options: .regularExpression) != nil else {
            throw QagmError.message("GM 目录中的合并 XML 文件名无效：\(spec.file)")
        }
        guard !spec.idField.isEmpty && !labelField.isEmpty else {
            throw QagmError.message("GM 目录中的 TID 字段映射不完整：\(spec.name)")
        }
        let path = URL(fileURLWithPath: root).appendingPathComponent(spec.file)
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw QagmError.message("未找到合并 XML 文件：\(spec.file)（请确认本地已导表或 merge_xml 目录存在）")
        }
        let data = try Data(contentsOf: path)
        let delegate = RowParserDelegate(
            idField: spec.idField,
            labelField: labelField,
            scopeField: spec.scopeField,
            scope: scope,
            skipId: spec.skipId,
            filter: spec.filter
        )
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else {
            throw QagmError.message("解析 \(spec.file) 失败：\(parser.parserError?.localizedDescription ?? "XML 格式错误")")
        }
        return delegate.rows
    }

    static func stripColorTags(_ s: String) -> String {
        let range = NSRange(s.startIndex..., in: s)
        return colorTagRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readChoices(
        mergeXmlRoot: String,
        tables: [String: QagmTidTableSpec],
        source: QagmCatalogParamSource,
        paramType: String,
        scope: String,
        selectedTable: String
    ) throws -> [QagmCatalogChoice] {
        var tableNames: [String] = []
        if !selectedTable.isEmpty {
            tableNames = [selectedTable]
        } else {
            if !source.table.isEmpty { tableNames.append(source.table) }
            tableNames.append(contentsOf: source.additionalTables)
        }
        var results: [QagmCatalogChoice] = []
        var seen = Set<String>()

        for tName in tableNames {
            guard let spec = tables[tName] else {
                throw QagmError.message("目录中找不到 TID 表定义：\(tName)")
            }
            var namesByTid: [String: String] = [:]
            if let lf = spec.labelFrom {
                for refTableName in lf.tables {
                    if let refSpec = tables[refTableName],
                       let refRows = try? readRows(root: mergeXmlRoot, spec: refSpec, labelField: refSpec.labelField, scope: "") {
                        for (k, v) in refRows where !v.isEmpty && namesByTid[k] == nil {
                            namesByTid[k] = v
                        }
                    }
                }
            }
            let effectiveLabelField = (spec.labelFrom?.field.isEmpty == false) ? spec.labelFrom!.field : spec.labelField
            let rows = try readRows(root: mergeXmlRoot, spec: spec, labelField: effectiveLabelField, scope: scope)
            for (rawId, rawVal) in rows {
                guard QagmCatalogFormatter.matchesType(rawId, type: paramType) else { continue }
                guard seen.insert(rawId).inserted else { continue }
                let rawName = (spec.labelFrom?.field.isEmpty == false) ? (namesByTid[rawVal] ?? "") : rawVal
                let clean = stripColorTags(rawName)
                let label = (clean.isEmpty || clean == rawId) ? rawId : "\(clean) · \(rawId)"
                results.append(QagmCatalogChoice(value: rawId, label: label))
            }
        }
        return results
    }
}

// MARK: - Command Formatter & Type Validator (aligned with ServerGmCatalogPage.cs.txt)

enum QagmCatalogFormatter {
    static let maxChatUTF8Bytes = 512

    static func matchesType(_ value: String, type: String) -> Bool {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case "int32": return Int32(v) != nil
        case "uint32": return UInt32(v) != nil
        case "int64": return Int64(v) != nil
        case "uint64": return UInt64(v) != nil
        case "float":
            guard let f = Float(v), f.isFinite else { return false }
            return true
        case "double":
            guard let d = Double(v), d.isFinite else { return false }
            return true
        case "bool":
            return v == "0" || v == "1" || v == "true" || v == "false"
        case "text":
            return true
        default:
            return false
        }
    }

    static func isValidRid(_ raw: String) -> Bool {
        guard let v = UInt64(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return v != 0
    }

    static func parseBracketList(_ raw: String, accepts: (String) -> Bool, maxCount: Int) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return nil }
        let inner = String(trimmed.dropFirst().dropLast())
        let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !parts.isEmpty else { return nil }
        if maxCount > 0 && parts.count > maxCount { return nil }
        for item in parts {
            if !accepts(item) { return nil }
        }
        return parts
    }

    static func formatCommand(_ cmd: QagmCatalogCommand, values: [String]) throws -> String {
        var out = cmd.name
        if let params = cmd.parameters {
            var skippedOptional = false
            for (idx, param) in params.enumerated() {
                let rawVal = idx < values.count ? values[idx].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                if rawVal.isEmpty {
                    if !param.optional {
                        throw QagmError.message("请填写「\(param.displayLabel)」")
                    }
                    skippedOptional = true
                    continue
                }
                if skippedOptional {
                    throw QagmError.message("请先填写「\(param.displayLabel)」之前的可选参数")
                }
                if param.rawTail {
                    out += " " + rawVal
                    continue
                }
                if param.spread {
                    guard let entries = parseBracketList(rawVal, accepts: { matchesType($0, type: "int32") }, maxCount: 0) else {
                        throw QagmError.message("请按 [101,102] 的格式填写「\(param.displayLabel)」")
                    }
                    out += " " + entries.joined(separator: " ")
                    continue
                }
                if !matchesType(rawVal, type: param.type) {
                    throw QagmError.message("「\(param.displayLabel)」的类型应为 \(param.type)")
                }
                if param.source?.isRid == true && param.elementType == "uint64" {
                    let maxC = param.source?.maxCount ?? 0
                    if parseBracketList(rawVal, accepts: isValidRid, maxCount: maxC) == nil {
                        throw QagmError.message("请按 [rid1,rid2] 格式填写 RID 列表" + (maxC > 0 ? "（最多 \(maxC) 个）" : ""))
                    }
                }
                if rawVal.contains("\\\"") {
                    throw QagmError.message("「\(param.displayLabel)」不能包含反斜杠加引号")
                }
                if rawVal.contains(" ") || rawVal.contains("\"") {
                    out += " \\\"\(rawVal)\\\""
                } else {
                    out += " " + rawVal
                }
            }
        } else {
            let tail = values.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !tail.isEmpty { out += " " + tail }
        }

        if out.contains("\0") || out.contains("\r") || out.contains("\n") || out.contains("\t") {
            throw QagmError.message("GM 指令必须在一行内")
        }
        if out.utf8.count >= maxChatUTF8Bytes {
            throw QagmError.message("GM 指令长度超过服务器 512 字节聊天限制")
        }
        return out
    }
}

// MARK: - Server GM Catalog Store

@MainActor
final class QagmCatalogStore: ObservableObject {
    @Published var catalogPath: String = ""
    @Published var mergeXmlRoot: String = ""
    @Published var commands: [QagmCatalogCommand] = []
    @Published var categories: [String] = []
    @Published var tidTables: [String: QagmTidTableSpec] = [:]
    @Published var battleAttributes: [QagmBattleAttribute] = []
    @Published var favorites: Set<String> = []
    @Published var loadError: String? = nil
    @Published var loadedCount: Int = 0
    @Published var activeSceneKey: String = ""

    private static let favoritesURL: URL = AppPaths.supportDir
        .appendingPathComponent("qagm", isDirectory: true)
        .appendingPathComponent("gm_favorites.json")

    private static let gmAliases: [String: String] = [
        "qcr": "quest_clear_and_reset", "qrcr": "quest_reset_commit_record",
        "aq": "quest_accept", "cq": "quest_commit", "cqs": "quest_force_step",
        "rqa": "quest_reset_all", "quest_reset": "quest_reset_all",
        "ae": "addexp", "lu": "level_up", "iw": "inst_win",
        "fftd": "fast_forward_to_datetime", "ffbs": "fast_forward_by_seconds",
        "sa": "start_activity", "ea": "end_activity", "bg": "buy_goods",
        "im": "inc_money", "aec": "add_equip", "git": "gen_item_test",
        "cs": "cast_spl", "osl": "open_spl_log", "oslt": "open_spl_log_tid",
        "oslc": "open_spl_log_caster", "csl": "close_spl_log",
        "st": "set_talent", "ct": "clear_talent", "atp": "add_talent_points",
        "mm": "create_monster", "killmonster": "kill_monster",
    ]

    init() {
        loadFavorites()
    }

    func configureWorkspace(_ workspaceRoot: String) {
        let ws = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return }
        if catalogPath.isEmpty {
            catalogPath = URL(fileURLWithPath: ws)
                .appendingPathComponent("client/dev/server/doc/gm/qagm_commands.json").path
        }
        if mergeXmlRoot.isEmpty {
            mergeXmlRoot = URL(fileURLWithPath: ws)
                .appendingPathComponent("client/dev/design/output/public_output/merge_xml").path
        }
        if commands.isEmpty && loadError == nil && FileManager.default.fileExists(atPath: catalogPath) {
            reload()
        }
    }

    func updateSceneKey(bridgeURL: String, status: QagmBridgeStatus?) {
        let next: String
        if let st = status, st.isConnected, !st.roleRid.isEmpty, st.roleRid != "0", st.mapId > 0 {
            next = "\(bridgeURL)\n\(st.roleRid)\n\(st.mapId)"
        } else {
            next = ""
        }
        if next != activeSceneKey {
            activeSceneKey = next
        }
    }

    func reload(customPath: String? = nil) {
        if let customPath, !customPath.isEmpty {
            catalogPath = customPath
        }
        let path = catalogPath
        guard !path.isEmpty else {
            loadError = "未配置工作区，请点击「选择目录文件…」加载 qagm_commands.json"
            return
        }
        guard FileManager.default.fileExists(atPath: path) else {
            loadError = "未找到 GM 目录文件：\(path)"
            commands = []
            battleAttributes = []
            return
        }

        do {
            let parsed = try Self.parseCatalogFile(path: path)
            self.commands = parsed.commands
            self.categories = parsed.categories
            self.tidTables = parsed.tidTables
            self.battleAttributes = parsed.battleAttributes
            self.loadedCount = parsed.rawCount
            self.loadError = nil
        } catch {
            self.loadError = error.localizedDescription
            self.commands = []
            self.battleAttributes = []
        }
    }

    func isFavorite(_ cmd: QagmCatalogCommand) -> Bool {
        if favorites.contains(cmd.name) { return true }
        return cmd.aliases.contains { favorites.contains($0) }
    }

    func toggleFavorite(_ cmd: QagmCatalogCommand) {
        if isFavorite(cmd) {
            favorites.remove(cmd.name)
            for a in cmd.aliases { favorites.remove(a) }
        } else {
            favorites.insert(cmd.name)
        }
        saveFavorites()
    }

    private func loadFavorites() {
        guard let data = try? Data(contentsOf: Self.favoritesURL),
              let list = try? JSONDecoder().decode([String].self, from: data) else { return }
        favorites = Set(list)
    }

    private func saveFavorites() {
        let dir = Self.favoritesURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(favorites.sorted()) {
            try? data.write(to: Self.favoritesURL, options: .atomic)
        }
    }

    /// Queries live scene RIDs (Self -> LockedTarget -> sorted scene units) with double /status sceneKey guard.
    func queryLiveRids(bridge: QagmBridgeClient, baseURL: String) async throws -> QagmRidSnapshot {
        let status1 = try await bridge.getStatus(baseURL: baseURL, probe: false)
        guard status1.isConnected, !status1.roleRid.isEmpty, status1.roleRid != "0", status1.mapId > 0 else {
            throw QagmError.message("请先连接客户端并进入地图，也可以手工输入 RID")
        }
        let sceneKey = "\(baseURL)\n\(status1.roleRid)\n\(status1.mapId)"
        let selfRid = status1.roleRid

        var names: [String: String] = [:]
        if let units = try? await bridge.getNpcList(baseURL: baseURL, filter: "", typeMask: -1, includeUntyped: 0) {
            for row in units.items {
                if QagmCatalogFormatter.isValidRid(row.rid) && names[row.rid] == nil {
                    names[row.rid] = row.name
                }
            }
        }

        var lockedRid = ""
        if let bState = try? await bridge.getBattleState(baseURL: baseURL, rid: selfRid) {
            for row in bState.items where row.rid == selfRid && !row.lockedTargetRid.isEmpty {
                lockedRid = row.lockedTargetRid
                break
            }
        }

        // Re-check /status to guarantee role/map did not switch mid-query
        let status2 = try await bridge.getStatus(baseURL: baseURL, probe: false)
        let sceneKey2 = (status2.isConnected && !status2.roleRid.isEmpty && status2.mapId > 0)
            ? "\(baseURL)\n\(status2.roleRid)\n\(status2.mapId)"
            : ""
        guard sceneKey2 == sceneKey else {
            throw QagmError.message("客户端角色或地图已变化，请重新选取实例")
        }

        var choices: [QagmCatalogChoice] = []
        if QagmCatalogFormatter.isValidRid(selfRid) {
            choices.append(QagmCatalogChoice(value: selfRid, label: "自己 · \(status1.roleName) · \(selfRid)"))
        }
        if QagmCatalogFormatter.isValidRid(lockedRid) && lockedRid != selfRid {
            let n = names[lockedRid] ?? ""
            choices.append(QagmCatalogChoice(value: lockedRid, label: "锁定目标 · \(n.isEmpty ? lockedRid : "\(n) · \(lockedRid)")"))
        }
        var rest: [QagmCatalogChoice] = []
        for (k, v) in names where k != selfRid && k != lockedRid {
            rest.append(QagmCatalogChoice(value: k, label: v.isEmpty ? k : "\(v) · \(k)"))
        }
        rest.sort { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        choices.append(contentsOf: rest)
        return QagmRidSnapshot(sceneKey: sceneKey, choices: choices)
    }

    // MARK: - JSON Parser

    private struct ParsedCatalog {
        let commands: [QagmCatalogCommand]
        let categories: [String]
        let tidTables: [String: QagmTidTableSpec]
        let battleAttributes: [QagmBattleAttribute]
        let rawCount: Int
    }

    private static func parseCatalogFile(path: String) throws -> ParsedCatalog {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QagmError.message("qagm_commands.json 根节点不是 JSON 对象")
        }
        let version = (root["schema_version"] as? NSNumber)?.intValue ?? 0
        guard version == 1, let rawCommands = root["commands"] as? [[String: Any]] else {
            throw QagmError.message("不支持的 GM 目录格式（需要 schema_version == 1）")
        }

        // Parse tid_tables
        var tidTables: [String: QagmTidTableSpec] = [:]
        if let rawTables = root["tid_tables"] as? [String: [String: Any]] {
            for (tName, tObj) in rawTables {
                var filter: QagmTidTableFilter? = nil
                if let fObj = tObj["filter"] as? [String: Any] {
                    filter = QagmTidTableFilter(
                        field: fObj["field"] as? String ?? "",
                        value: (fObj["value"] as? String) ?? (fObj["value"] as? NSNumber)?.stringValue ?? "",
                        nonzero: (fObj["nonzero"] as? Bool) ?? false
                    )
                }
                var labelFrom: QagmTidLabelFrom? = nil
                if let lfObj = tObj["label_from"] as? [String: Any] {
                    labelFrom = QagmTidLabelFrom(
                        field: lfObj["field"] as? String ?? "",
                        tables: lfObj["tables"] as? [String] ?? []
                    )
                }
                tidTables[tName] = QagmTidTableSpec(
                    name: tName,
                    file: tObj["file"] as? String ?? "",
                    idField: tObj["id_field"] as? String ?? "",
                    labelField: tObj["label_field"] as? String ?? "",
                    scopeField: tObj["scope_field"] as? String ?? "",
                    skipId: (tObj["skip_id"] as? String) ?? (tObj["skip_id"] as? NSNumber)?.stringValue ?? "",
                    filter: filter,
                    labelFrom: labelFrom
                )
            }
        }

        // Alias folding (fold identical commands declared in gmAliases)
        var byName: [String: [String: Any]] = [:]
        for obj in rawCommands {
            if let n = obj["name"] as? String, !n.isEmpty { byName[n] = obj }
        }
        var groupedAliases: [String: [String]] = [:]
        var hiddenAliases = Set<String>()
        for (aliasName, canonicalName) in gmAliases {
            guard let aObj = byName[aliasName], let cObj = byName[canonicalName],
                  isEquivalentCommand(aObj, cObj) else { continue }
            groupedAliases[canonicalName, default: []].append(aliasName)
            hiddenAliases.insert(aliasName)
        }

        var commands: [QagmCatalogCommand] = []
        var catSet = Set<String>()
        var battleAttrs: [QagmBattleAttribute] = []

        for obj in rawCommands {
            guard let name = obj["name"] as? String, !name.isEmpty else { continue }
            if hiddenAliases.contains(name) { continue }
            let visibility = obj["visibility"] as? String ?? "public"
            let title = obj["title"] as? String ?? ""
            let category = (obj["category"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "待整理"
            catSet.insert(category)

            var params: [QagmCatalogParam]? = nil
            if let rawParams = obj["parameters"] as? [[String: Any]] {
                params = rawParams.enumerated().map { idx, pObj in
                    var opts: [QagmCatalogOption] = []
                    if let rawOpts = pObj["options"] as? [String: Any] {
                        opts = rawOpts.map { k, v in
                            QagmCatalogOption(key: k, label: (v as? String) ?? "\(v)")
                        }.sorted { a, b in
                            if let ia = Int(a.key), let ib = Int(b.key) { return ia < ib }
                            return a.key.localizedCaseInsensitiveCompare(b.key) == .orderedAscending
                        }
                    }
                    var src: QagmCatalogParamSource? = nil
                    if let sObj = pObj["source"] as? [String: Any] {
                        var cases: [String: String] = [:]
                        if let rawCases = sObj["cases"] as? [String: Any] {
                            for (ck, cv) in rawCases {
                                if let s = cv as? String { cases[ck] = s }
                            }
                        }
                        src = QagmCatalogParamSource(
                            kind: sObj["kind"] as? String ?? "",
                            table: sObj["table"] as? String ?? "",
                            additionalTables: sObj["additional_tables"] as? [String] ?? [],
                            scopeParam: sObj["scope_param"] as? String ?? "",
                            selectorParam: sObj["selector"] as? String ?? "",
                            selectorCases: cases,
                            maxCount: (sObj["max_count"] as? NSNumber)?.intValue ?? 0
                        )
                    }
                    return QagmCatalogParam(
                        index: idx,
                        name: pObj["name"] as? String ?? "arg\(idx)",
                        type: pObj["type"] as? String ?? "text",
                        elementType: pObj["element_type"] as? String ?? "",
                        label: pObj["label"] as? String ?? "",
                        optional: (pObj["optional"] as? Bool) ?? false,
                        rawTail: (pObj["raw_tail"] as? Bool) ?? false,
                        spread: (pObj["spread"] as? Bool) ?? false,
                        options: opts,
                        source: src
                    )
                }
            }

            if name == "set_battle_attr", let ps = params, ps.count >= 1 {
                battleAttrs = ps[0].options.compactMap { opt in
                    guard let id = Int(opt.key), id > 0, !opt.label.isEmpty else { return nil }
                    let cleaned = opt.label.replacingOccurrences(of: "属性类型-", with: "")
                    return QagmBattleAttribute(id: id, label: cleaned)
                }.sorted { $0.id < $1.id }
            }

            commands.append(QagmCatalogCommand(
                name: name,
                aliases: (groupedAliases[name] ?? []).sorted(),
                service: obj["service"] as? String ?? "",
                visibility: visibility,
                title: title,
                category: category,
                description: obj["description"] as? String ?? "",
                notes: obj["notes"] as? String ?? "",
                parameters: params
            ))
        }

        let sortedCats = catSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return ParsedCatalog(
            commands: commands,
            categories: sortedCats,
            tidTables: tidTables,
            battleAttributes: battleAttrs,
            rawCount: rawCommands.count
        )
    }

    private static func isEquivalentCommand(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        var ac = a; ac.removeValue(forKey: "name")
        var bc = b; bc.removeValue(forKey: "name")
        guard let da = try? JSONSerialization.data(withJSONObject: ac, options: [.sortedKeys]),
              let db = try? JSONSerialization.data(withJSONObject: bc, options: [.sortedKeys]) else {
            return false
        }
        return da == db
    }
}
