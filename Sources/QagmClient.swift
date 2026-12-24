import Foundation
import AppKit

// MARK: - Resilient JSON Decoding Helpers (64-bit string IDs)

extension KeyedDecodingContainer {
    func decodeLossyString(forKey key: Key, default fallback: String = "") -> String {
        if let s = try? decode(String.self, forKey: key) { return s }
        if let i = try? decode(Int64.self, forKey: key) { return String(i) }
        if let u = try? decode(UInt64.self, forKey: key) { return String(u) }
        if let d = try? decode(Double.self, forKey: key) { return String(d) }
        return fallback
    }

    func decodeLossyInt(forKey key: Key, default fallback: Int = 0) -> Int {
        if let i = try? decode(Int.self, forKey: key) { return i }
        if let s = try? decode(String.self, forKey: key), let i = Int(s.trimmingCharacters(in: .whitespaces)) { return i }
        if let b = try? decode(Bool.self, forKey: key) { return b ? 1 : 0 }
        return fallback
    }

    func decodeLossyInt64(forKey key: Key, default fallback: Int64 = 0) -> Int64 {
        if let i = try? decode(Int64.self, forKey: key) { return i }
        if let s = try? decode(String.self, forKey: key), let i = Int64(s.trimmingCharacters(in: .whitespaces)) { return i }
        return fallback
    }

    func decodeLossyDouble(forKey key: Key, default fallback: Double = 0) -> Double {
        if let d = try? decode(Double.self, forKey: key) { return d }
        if let s = try? decode(String.self, forKey: key), let d = Double(s.trimmingCharacters(in: .whitespaces)) { return d }
        return fallback
    }

    func decodeLossyBool(forKey key: Key, default fallback: Bool = false) -> Bool {
        if let b = try? decode(Bool.self, forKey: key) { return b }
        if let i = try? decode(Int.self, forKey: key) { return i != 0 }
        if let s = try? decode(String.self, forKey: key) {
            let low = s.trimmingCharacters(in: .whitespaces).lowercased()
            if low == "true" || low == "1" { return true }
            if low == "false" || low == "0" { return false }
        }
        return fallback
    }
}

// MARK: - Wire DTOs

struct QagmBridgeFileInfo: Decodable, Sendable {
    let port: Int
    let processId: Int?
}

struct QagmBridgeStatus: Decodable, Equatable, Sendable {
    var running: Bool = false
    var port: Int = 0
    var isEditor: Bool = false
    var isConnected: Bool = false
    var productName: String = ""
    var version: String = ""
    var roleName: String = ""
    var roleRid: String = ""
    var mapId: Int = 0
    var serverTimeReady: Bool = false
    var serverTimeUnix: String = ""

    enum CodingKeys: String, CodingKey {
        case running, port, isEditor, isConnected, productName, version, roleName, roleRid, mapId, serverTimeReady, serverTimeUnix
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        running = c.decodeLossyBool(forKey: .running)
        port = c.decodeLossyInt(forKey: .port)
        isEditor = c.decodeLossyBool(forKey: .isEditor)
        isConnected = c.decodeLossyBool(forKey: .isConnected)
        productName = c.decodeLossyString(forKey: .productName)
        version = c.decodeLossyString(forKey: .version)
        roleName = c.decodeLossyString(forKey: .roleName)
        roleRid = c.decodeLossyString(forKey: .roleRid)
        mapId = c.decodeLossyInt(forKey: .mapId)
        serverTimeReady = c.decodeLossyBool(forKey: .serverTimeReady)
        serverTimeUnix = c.decodeLossyString(forKey: .serverTimeUnix)
    }

    var isLoggedIn: Bool {
        !roleName.trimmingCharacters(in: .whitespaces).isEmpty
            && !roleRid.trimmingCharacters(in: .whitespaces).isEmpty
            && roleRid != "0"
    }
}

struct QagmGmResponse: Decodable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var msg: String = ""
    var okCount: Int = 0
    var failCount: Int = 0
    var isEditor: Bool = false
    var isConnected: Bool = false

    enum CodingKeys: String, CodingKey {
        case ok, error, msg, okCount, failCount, isEditor, isConnected
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        msg = c.decodeLossyString(forKey: .msg)
        okCount = c.decodeLossyInt(forKey: .okCount)
        failCount = c.decodeLossyInt(forKey: .failCount)
        isEditor = c.decodeLossyBool(forKey: .isEditor)
        isConnected = c.decodeLossyBool(forKey: .isConnected)
    }

    var effectiveError: String {
        let e = error.isEmpty ? msg : error
        return e.isEmpty ? "桥接返回失败" : e
    }
}

struct QagmMonitorItem: Decodable, Identifiable, Equatable, Sendable {
    var seq: Int64 = 0
    var timeMs: Int64 = 0
    var epochMs: Int64 = 0
    var kind: String = ""
    var target: String = ""
    var before: Int64 = 0
    var after: Int64 = 0
    var delta: Int64 = 0
    var id: Int64 { seq }

    enum CodingKeys: String, CodingKey {
        case seq, timeMs, epochMs, kind, target, before, after, delta
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = c.decodeLossyInt64(forKey: .seq)
        timeMs = c.decodeLossyInt64(forKey: .timeMs)
        epochMs = c.decodeLossyInt64(forKey: .epochMs)
        kind = c.decodeLossyString(forKey: .kind)
        target = c.decodeLossyString(forKey: .target)
        before = c.decodeLossyInt64(forKey: .before)
        after = c.decodeLossyInt64(forKey: .after)
        delta = c.decodeLossyInt64(forKey: .delta)
    }

    var kindLabel: String {
        switch kind.lowercased() {
        case "attr": return "属性"
        case "money": return "货币"
        case "item": return "道具"
        default: return kind
        }
    }
}

struct QagmMonitorResponse: Decodable, Sendable {
    var ok: Bool = false
    var enabled: Bool = false
    var lastSeq: Int64 = 0
    var items: [QagmMonitorItem] = []

    enum CodingKeys: String, CodingKey { case ok, enabled, lastSeq, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        enabled = c.decodeLossyBool(forKey: .enabled)
        lastSeq = c.decodeLossyInt64(forKey: .lastSeq)
        items = (try? c.decode([QagmMonitorItem].self, forKey: .items)) ?? []
    }
}

struct QagmLlmVerbItem: Decodable, Identifiable, Equatable, Sendable {
    var seq: Int64 = 0
    var timestamp: String = ""
    var result: Int = 0
    var actionType: String = ""
    var sourceName: String = ""
    var targetName: String = ""
    var content: String = ""
    var reason: String = ""
    var requestId: String = ""
    var id: Int64 { seq }

    enum CodingKeys: String, CodingKey {
        case seq, timestamp, result, actionType, sourceName, targetName, content, reason, requestId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = c.decodeLossyInt64(forKey: .seq)
        timestamp = c.decodeLossyString(forKey: .timestamp)
        result = c.decodeLossyInt(forKey: .result)
        actionType = c.decodeLossyString(forKey: .actionType)
        sourceName = c.decodeLossyString(forKey: .sourceName)
        targetName = c.decodeLossyString(forKey: .targetName)
        content = c.decodeLossyString(forKey: .content)
        reason = c.decodeLossyString(forKey: .reason)
        requestId = c.decodeLossyString(forKey: .requestId)
    }
}

struct QagmLlmVerbsResponse: Decodable, Sendable {
    var ok: Bool = false
    var enabled: Bool = false
    var lastSeq: Int64 = 0
    var items: [QagmLlmVerbItem] = []

    enum CodingKeys: String, CodingKey { case ok, enabled, lastSeq, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        enabled = c.decodeLossyBool(forKey: .enabled)
        lastSeq = c.decodeLossyInt64(forKey: .lastSeq)
        items = (try? c.decode([QagmLlmVerbItem].self, forKey: .items)) ?? []
    }
}

struct QagmNpcTemplate: Decodable, Identifiable, Equatable, Hashable, Sendable {
    var tid: Int = 0
    var name: String = ""
    var display: String = ""
    var monsterType: Int = 0
    var inMap: Bool = false
    var id: Int { tid }

    enum CodingKeys: String, CodingKey { case tid, name, display, monsterType, inMap }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tid = c.decodeLossyInt(forKey: .tid)
        name = c.decodeLossyString(forKey: .name)
        display = c.decodeLossyString(forKey: .display)
        monsterType = c.decodeLossyInt(forKey: .monsterType)
        inMap = c.decodeLossyBool(forKey: .inMap)
    }

    var typeTitle: String {
        switch monsterType {
        case 1: return "演绎 NPC"
        case 2: return "表演 NPC"
        default: return "类型 \(monsterType)"
        }
    }
}

struct QagmNpcTemplateResponse: Decodable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var byMap: Bool = false
    var mapId: Int = 0
    var count: Int = 0
    var mapCount: Int = 0
    var allCount: Int = 0
    var typeDist: String = ""
    var items: [QagmNpcTemplate] = []

    enum CodingKeys: String, CodingKey {
        case ok, error, byMap, mapId, count, mapCount, allCount, typeDist, items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        byMap = c.decodeLossyBool(forKey: .byMap)
        mapId = c.decodeLossyInt(forKey: .mapId)
        count = c.decodeLossyInt(forKey: .count)
        mapCount = c.decodeLossyInt(forKey: .mapCount)
        allCount = c.decodeLossyInt(forKey: .allCount)
        typeDist = c.decodeLossyString(forKey: .typeDist)
        items = (try? c.decode([QagmNpcTemplate].self, forKey: .items)) ?? []
    }
}

struct QagmNpcListItem: Decodable, Identifiable, Equatable, Sendable {
    var rid: String = ""
    var name: String = ""
    var isPlayer: Bool = false
    var isNpc: Bool = false
    var id: String { rid }

    enum CodingKeys: String, CodingKey { case rid, name, isPlayer, isNpc }

    init(rid: String = "", name: String = "", isPlayer: Bool = false, isNpc: Bool = false) {
        self.rid = rid
        self.name = name
        self.isPlayer = isPlayer
        self.isNpc = isNpc
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rid = c.decodeLossyString(forKey: .rid)
        name = c.decodeLossyString(forKey: .name)
        isPlayer = c.decodeLossyBool(forKey: .isPlayer)
        isNpc = c.decodeLossyBool(forKey: .isNpc)
    }
}

struct QagmNpcListResponse: Decodable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var count: Int = 0
    var items: [QagmNpcListItem] = []

    enum CodingKeys: String, CodingKey { case ok, error, count, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        count = c.decodeLossyInt(forKey: .count)
        items = (try? c.decode([QagmNpcListItem].self, forKey: .items)) ?? []
    }
}

struct QagmNpcAttr: Decodable, Identifiable, Equatable, Sendable {
    var attrId: Int = 0
    var attrName: String = ""
    var label: String = ""
    var value: String = ""
    var curValue: String = ""
    var dataType: String = ""
    var scope: String = ""
    var editable: Bool = false
    var editHint: String = ""
    var commandKind: String = "server"
    var setCmd: String = ""
    var id: String { "\(attrId)_\(scope)_\(attrName)" }

    enum CodingKeys: String, CodingKey {
        case attrId, attrName, label, value, curValue, dataType, scope, editable, editHint, commandKind, setCmd
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        attrId = c.decodeLossyInt(forKey: .attrId)
        attrName = c.decodeLossyString(forKey: .attrName)
        label = c.decodeLossyString(forKey: .label)
        value = c.decodeLossyString(forKey: .value)
        curValue = c.decodeLossyString(forKey: .curValue)
        dataType = c.decodeLossyString(forKey: .dataType)
        scope = c.decodeLossyString(forKey: .scope)
        editable = c.decodeLossyBool(forKey: .editable)
        editHint = c.decodeLossyString(forKey: .editHint)
        commandKind = c.decodeLossyString(forKey: .commandKind, default: "server")
        setCmd = c.decodeLossyString(forKey: .setCmd)
    }
}

struct QagmKeyValue: Decodable, Identifiable, Equatable, Sendable {
    var label: String = ""
    var value: String = ""
    var id: String { "\(label)_\(value)" }

    enum CodingKeys: String, CodingKey { case label, value }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = c.decodeLossyString(forKey: .label)
        value = c.decodeLossyString(forKey: .value)
    }
}

struct QagmNpcDetailResponse: Decodable, Equatable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var rid: String = ""
    var tid: Int = 0
    var globalId: String = ""
    var name: String = ""
    var isNpc: Bool = false
    var isSelf: Bool = false
    var localPos: String = ""
    var serverPos: String = ""
    var attrOffset: Int = 0
    var attrCount: Int = 0
    var attrTotal: Int = 0
    var hasMore: Bool = false
    var attrs: [QagmNpcAttr] = []
    var infos: [QagmKeyValue] = []

    enum CodingKeys: String, CodingKey {
        case ok, error, rid, tid, globalId, name, isNpc, isSelf, localPos, serverPos
        case attrOffset, attrCount, attrTotal, hasMore, attrs, infos
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        rid = c.decodeLossyString(forKey: .rid)
        tid = c.decodeLossyInt(forKey: .tid)
        globalId = c.decodeLossyString(forKey: .globalId)
        name = c.decodeLossyString(forKey: .name)
        isNpc = c.decodeLossyBool(forKey: .isNpc)
        isSelf = c.decodeLossyBool(forKey: .isSelf)
        localPos = c.decodeLossyString(forKey: .localPos)
        serverPos = c.decodeLossyString(forKey: .serverPos)
        attrOffset = c.decodeLossyInt(forKey: .attrOffset)
        attrCount = c.decodeLossyInt(forKey: .attrCount)
        attrTotal = c.decodeLossyInt(forKey: .attrTotal)
        hasMore = c.decodeLossyBool(forKey: .hasMore)
        attrs = (try? c.decode([QagmNpcAttr].self, forKey: .attrs)) ?? []
        infos = (try? c.decode([QagmKeyValue].self, forKey: .infos)) ?? []
    }
}

struct QagmKeyValueResponse: Decodable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var items: [QagmKeyValue] = []

    enum CodingKeys: String, CodingKey { case ok, error, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        items = (try? c.decode([QagmKeyValue].self, forKey: .items)) ?? []
    }
}

struct QagmEntityItem: Decodable, Identifiable, Equatable, Sendable {
    var rid: String = ""
    var tid: Int = 0
    var name: String = ""
    var stage: Int = 0
    var interactable: Bool = false
    var distance: Int = 0
    var id: String { rid }

    enum CodingKeys: String, CodingKey { case rid, tid, name, stage, interactable, distance }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rid = c.decodeLossyString(forKey: .rid)
        tid = c.decodeLossyInt(forKey: .tid)
        name = c.decodeLossyString(forKey: .name)
        stage = c.decodeLossyInt(forKey: .stage)
        interactable = c.decodeLossyBool(forKey: .interactable)
        distance = c.decodeLossyInt(forKey: .distance)
    }
}

struct QagmEntityListResponse: Decodable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var count: Int = 0
    var items: [QagmEntityItem] = []

    enum CodingKeys: String, CodingKey { case ok, error, count, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        count = c.decodeLossyInt(forKey: .count)
        items = (try? c.decode([QagmEntityItem].self, forKey: .items)) ?? []
    }
}

struct QagmCombatState: Decodable, Equatable, Sendable {
    var ok: Bool = false
    var damageNumbers: Bool = false
    var playerInvincible: Bool = false
    var runtimeCollisionWire: Bool = false
    var infiniteHp: Bool = false
    var infiniteMp: Bool = false
    var infiniteSp: Bool = false
    var infiniteEssenceBlood: Bool = false
    var hitActionImmune: Bool = false
    var hitMoveImmune: Bool = false
    var clientAi: Bool = true
    var damageRatio: Double = 1.0
    var speedRatio: Double = 1.0
    var knownFields: Set<String> = []

    enum CodingKeys: String, CodingKey {
        case ok, damageNumbers, playerInvincible, runtimeCollisionWire
        case infiniteHp, infiniteMp, infiniteSp, infiniteEssenceBlood
        case hitActionImmune, hitMoveImmune, clientAi, damageRatio, speedRatio
    }

    init() {}

    func isKnown(_ key: String) -> Bool {
        ok && knownFields.contains(key)
    }

    func numericValue(for key: String) -> Double? {
        guard isKnown(key) else { return nil }
        switch key {
        case "damageNumbers": return damageNumbers ? 1 : 0
        case "playerInvincible": return playerInvincible ? 1 : 0
        case "runtimeCollisionWire": return runtimeCollisionWire ? 1 : 0
        case "infiniteHp": return infiniteHp ? 1 : 0
        case "infiniteMp": return infiniteMp ? 1 : 0
        case "infiniteSp": return infiniteSp ? 1 : 0
        case "infiniteEssenceBlood": return infiniteEssenceBlood ? 1 : 0
        case "hitActionImmune": return hitActionImmune ? 1 : 0
        case "hitMoveImmune": return hitMoveImmune ? 1 : 0
        case "clientAi": return clientAi ? 1 : 0
        case "damageRatio": return damageRatio
        case "speedRatio": return speedRatio
        default: return nil
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        var known = Set<String>()
        func mark(_ k: CodingKeys) {
            if c.contains(k), (try? c.decodeNil(forKey: k)) == false {
                known.insert(k.rawValue)
            }
        }
        mark(.damageNumbers); damageNumbers = c.decodeLossyBool(forKey: .damageNumbers)
        mark(.playerInvincible); playerInvincible = c.decodeLossyBool(forKey: .playerInvincible)
        mark(.runtimeCollisionWire); runtimeCollisionWire = c.decodeLossyBool(forKey: .runtimeCollisionWire)
        mark(.infiniteHp); infiniteHp = c.decodeLossyBool(forKey: .infiniteHp)
        mark(.infiniteMp); infiniteMp = c.decodeLossyBool(forKey: .infiniteMp)
        mark(.infiniteSp); infiniteSp = c.decodeLossyBool(forKey: .infiniteSp)
        mark(.infiniteEssenceBlood); infiniteEssenceBlood = c.decodeLossyBool(forKey: .infiniteEssenceBlood)
        mark(.hitActionImmune); hitActionImmune = c.decodeLossyBool(forKey: .hitActionImmune)
        mark(.hitMoveImmune); hitMoveImmune = c.decodeLossyBool(forKey: .hitMoveImmune)
        mark(.clientAi); clientAi = c.decodeLossyBool(forKey: .clientAi, default: true)
        mark(.damageRatio); damageRatio = c.decodeLossyDouble(forKey: .damageRatio, default: 1.0)
        mark(.speedRatio); speedRatio = c.decodeLossyDouble(forKey: .speedRatio, default: 1.0)
        knownFields = known
    }
}

struct QagmBattleRef: Decodable, Identifiable, Equatable, Sendable {
    var kind: String = ""
    var rid: String = ""
    var targetRid: String = ""
    var name: String = ""
    var id: String { "\(kind)_\(rid)_\(name)" }

    enum CodingKeys: String, CodingKey { case kind, rid, targetRid, name }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = c.decodeLossyString(forKey: .kind)
        rid = c.decodeLossyString(forKey: .rid)
        targetRid = c.decodeLossyString(forKey: .targetRid)
        name = c.decodeLossyString(forKey: .name)
    }
}

struct QagmBattleStateItem: Decodable, Identifiable, Equatable, Sendable {
    var rid: String = ""
    var hasUnit: Bool = false
    var isFighting: Bool = false
    var isInNpcBattle: Bool = false
    var hasLockedTarget: Bool = false
    var lockedTargetRid: String = ""
    var btName: String = ""
    var btRunning: Bool = false
    var btNode: String = ""
    var timeActions: [String] = []
    var emitters: [QagmBattleRef] = []
    var projectiles: [QagmBattleRef] = []
    var id: String { rid.isEmpty ? UUID().uuidString : rid }

    enum CodingKeys: String, CodingKey {
        case rid, hasUnit, isFighting, isInNpcBattle, hasLockedTarget, lockedTargetRid
        case btName, btRunning, btNode, timeActions, emitters, projectiles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rid = c.decodeLossyString(forKey: .rid)
        hasUnit = c.decodeLossyBool(forKey: .hasUnit)
        isFighting = c.decodeLossyBool(forKey: .isFighting)
        isInNpcBattle = c.decodeLossyBool(forKey: .isInNpcBattle)
        hasLockedTarget = c.decodeLossyBool(forKey: .hasLockedTarget)
        lockedTargetRid = c.decodeLossyString(forKey: .lockedTargetRid)
        btName = c.decodeLossyString(forKey: .btName)
        btRunning = c.decodeLossyBool(forKey: .btRunning)
        btNode = c.decodeLossyString(forKey: .btNode)
        timeActions = (try? c.decode([String].self, forKey: .timeActions)) ?? []
        emitters = (try? c.decode([QagmBattleRef].self, forKey: .emitters)) ?? []
        projectiles = (try? c.decode([QagmBattleRef].self, forKey: .projectiles)) ?? []
    }
}

struct QagmBattleStateResponse: Decodable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var items: [QagmBattleStateItem] = []

    enum CodingKeys: String, CodingKey { case ok, error, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        items = (try? c.decode([QagmBattleStateItem].self, forKey: .items)) ?? []
    }
}

struct QagmInitPosResponse: Decodable, Equatable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var mapId: Int = 0
    var x: Double = 0
    var y: Double = 0
    var z: Double = 0
    var currentOk: Bool = false
    var currentMapId: Int = 0
    var currentX: Double = 0
    var currentY: Double = 0
    var currentZ: Double = 0
    var currentError: String = ""

    enum CodingKeys: String, CodingKey {
        case ok, error, mapId, x, y, z, currentOk, currentMapId, currentX, currentY, currentZ, currentError
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        mapId = c.decodeLossyInt(forKey: .mapId)
        x = c.decodeLossyDouble(forKey: .x)
        y = c.decodeLossyDouble(forKey: .y)
        z = c.decodeLossyDouble(forKey: .z)
        currentOk = c.decodeLossyBool(forKey: .currentOk)
        currentMapId = c.decodeLossyInt(forKey: .currentMapId)
        currentX = c.decodeLossyDouble(forKey: .currentX)
        currentY = c.decodeLossyDouble(forKey: .currentY)
        currentZ = c.decodeLossyDouble(forKey: .currentZ)
        currentError = c.decodeLossyString(forKey: .currentError)
    }
}

// MARK: - Mission Debug DTOs

struct QagmMissionListItem: Decodable, Identifiable, Equatable, Hashable, Sendable {
    var k: String = "o"    // "o" ongoing, "s" succeeded, "f" failed
    var c: String = "vis"  // "vis", "hid", "llm"
    var gid: Int = 0
    var rid: String = ""
    var step: Int = 0
    var n: String = ""
    var st: String = ""
    var next: String = ""
    var trk: Bool = false
    var id: String { "\(k)_\(gid)_\(rid)" }

    enum CodingKeys: String, CodingKey { case k, c, gid, rid, step, n, st, next, trk }

    init(from decoder: Decoder) throws {
        let ctn = try decoder.container(keyedBy: CodingKeys.self)
        k = ctn.decodeLossyString(forKey: .k, default: "o")
        c = ctn.decodeLossyString(forKey: .c, default: "vis")
        gid = ctn.decodeLossyInt(forKey: .gid)
        rid = ctn.decodeLossyString(forKey: .rid)
        step = ctn.decodeLossyInt(forKey: .step)
        n = ctn.decodeLossyString(forKey: .n)
        st = ctn.decodeLossyString(forKey: .st)
        next = ctn.decodeLossyString(forKey: .next)
        trk = ctn.decodeLossyBool(forKey: .trk)
    }
}

struct QagmMissionListResponse: Decodable, Sendable {
    var ok: Bool = false
    var same: Bool = false
    var sig: String = ""
    var inGame: Bool = false
    var ignored: Int = 0
    var summary: String = ""
    var items: [QagmMissionListItem] = []

    enum CodingKeys: String, CodingKey { case ok, same, sig, inGame, ignored, summary, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        same = c.decodeLossyBool(forKey: .same)
        sig = c.decodeLossyString(forKey: .sig)
        inGame = c.decodeLossyBool(forKey: .inGame)
        ignored = c.decodeLossyInt(forKey: .ignored)
        summary = c.decodeLossyString(forKey: .summary)
        items = (try? c.decode([QagmMissionListItem].self, forKey: .items)) ?? []
    }
}

struct QagmMissionObj: Decodable, Identifiable, Equatable, Sendable {
    var i: Int = 0
    var type: String = ""
    var p: Int = 0
    var r: Int = 0
    var done: Bool = false
    var opt: Bool = false
    var rcOk: Bool = false
    var rc: String = ""
    var rcRun: Bool = false
    var desc: String = ""
    var id: Int { i }

    enum CodingKeys: String, CodingKey {
        case i, type, p, r, done, opt, rcOk, rc, rcRun, desc, name, hint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        i = c.decodeLossyInt(forKey: .i)
        type = c.decodeLossyString(forKey: .type)
        p = c.decodeLossyInt(forKey: .p)
        r = c.decodeLossyInt(forKey: .r)
        done = c.decodeLossyBool(forKey: .done)
        opt = c.decodeLossyBool(forKey: .opt)
        rcOk = c.decodeLossyBool(forKey: .rcOk)
        rc = c.decodeLossyString(forKey: .rc)
        rcRun = c.decodeLossyBool(forKey: .rcRun)
        let d1 = c.decodeLossyString(forKey: .desc)
        let d2 = c.decodeLossyString(forKey: .name)
        let d3 = c.decodeLossyString(forKey: .hint)
        desc = !d1.isEmpty ? d1 : (!d2.isEmpty ? d2 : d3)
    }
}

struct QagmMissionStep: Decodable, Identifiable, Equatable, Sendable {
    var tid: Int = 0
    var isCur: Bool = false
    var st: String = ""
    var sc: Int = 0
    var ns: Int = 0
    var nf: Int = 0
    var name: String = ""
    var objs: [QagmMissionObj] = []
    var id: Int { tid }

    enum CodingKeys: String, CodingKey { case tid, isCur, st, sc, ns, nf, name, desc, objs }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tid = c.decodeLossyInt(forKey: .tid)
        isCur = c.decodeLossyBool(forKey: .isCur)
        st = c.decodeLossyString(forKey: .st)
        sc = c.decodeLossyInt(forKey: .sc)
        ns = c.decodeLossyInt(forKey: .ns)
        nf = c.decodeLossyInt(forKey: .nf)
        let n1 = c.decodeLossyString(forKey: .name)
        let n2 = c.decodeLossyString(forKey: .desc)
        name = !n1.isEmpty ? n1 : n2
        objs = (try? c.decode([QagmMissionObj].self, forKey: .objs)) ?? []
    }
}

struct QagmMissionDetailResponse: Decodable, Equatable, Sendable {
    var ok: Bool = false
    var error: String = ""
    var gid: Int = 0
    var cur: Int = 0
    var curRid: String = ""
    var gst: String = ""
    var gstText: String = ""
    var name: String = ""
    var steps: [QagmMissionStep] = []

    enum CodingKeys: String, CodingKey { case ok, error, gid, cur, curRid, gst, gstText, name, steps }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        error = c.decodeLossyString(forKey: .error)
        gid = c.decodeLossyInt(forKey: .gid)
        cur = c.decodeLossyInt(forKey: .cur)
        curRid = c.decodeLossyString(forKey: .curRid)
        gst = c.decodeLossyString(forKey: .gst)
        gstText = c.decodeLossyString(forKey: .gstText)
        name = c.decodeLossyString(forKey: .name)
        steps = (try? c.decode([QagmMissionStep].self, forKey: .steps)) ?? []
    }
}

struct QagmMissionEvent: Decodable, Identifiable, Equatable, Sendable {
    var seq: Int64 = 0
    var t: String = ""
    var kind: String = ""
    var gid: Int = 0
    var g: String = ""
    var step: Int = 0
    var msg: String = ""
    var to: Int = 0
    var id: Int64 { seq }

    enum CodingKeys: String, CodingKey { case seq, t, kind, gid, g, step, msg, to }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = c.decodeLossyInt64(forKey: .seq)
        t = c.decodeLossyString(forKey: .t)
        kind = c.decodeLossyString(forKey: .kind)
        gid = c.decodeLossyInt(forKey: .gid)
        g = c.decodeLossyString(forKey: .g)
        step = c.decodeLossyInt(forKey: .step)
        msg = c.decodeLossyString(forKey: .msg)
        to = c.decodeLossyInt(forKey: .to)
    }
}

struct QagmMissionEventsResponse: Decodable, Sendable {
    var ok: Bool = false
    var boot: String = ""
    var last: Int64 = 0
    var items: [QagmMissionEvent] = []

    enum CodingKeys: String, CodingKey { case ok, boot, last, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        boot = c.decodeLossyString(forKey: .boot)
        last = c.decodeLossyInt64(forKey: .last)
        items = (try? c.decode([QagmMissionEvent].self, forKey: .items)) ?? []
    }
}

struct QagmMissionRcLog: Decodable, Identifiable, Equatable, Sendable {
    var seq: Int64 = 0
    var t: String = ""
    var sev: String = "info"
    var gid: Int = 0
    var step: Int = 0
    var msg: String = ""
    var id: Int64 { seq }

    enum CodingKeys: String, CodingKey { case seq, t, sev, gid, step, msg }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = c.decodeLossyInt64(forKey: .seq)
        t = c.decodeLossyString(forKey: .t)
        sev = c.decodeLossyString(forKey: .sev, default: "info")
        gid = c.decodeLossyInt(forKey: .gid)
        step = c.decodeLossyInt(forKey: .step)
        msg = c.decodeLossyString(forKey: .msg)
    }
}

struct QagmMissionRcResponse: Decodable, Equatable, Sendable {
    var ok: Bool = false
    var boot: String = ""
    var env: Bool = false
    var envErr: String = ""
    var state: String = "idle"
    var mode: String = ""
    var owner: String = ""
    var rid: String = ""
    var step: Int = 0
    var gid: Int = 0
    var idx: Int = -1
    var status: String = ""
    var hist: [String] = []
    var last: Int64 = 0
    var logs: [QagmMissionRcLog] = []

    enum CodingKeys: String, CodingKey {
        case ok, boot, env, envErr, state, mode, owner, rid, step, gid, idx, status, hist, last, logs
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        boot = c.decodeLossyString(forKey: .boot)
        env = c.decodeLossyBool(forKey: .env)
        envErr = c.decodeLossyString(forKey: .envErr)
        state = c.decodeLossyString(forKey: .state, default: "idle")
        mode = c.decodeLossyString(forKey: .mode)
        owner = c.decodeLossyString(forKey: .owner)
        rid = c.decodeLossyString(forKey: .rid)
        step = c.decodeLossyInt(forKey: .step)
        gid = c.decodeLossyInt(forKey: .gid)
        idx = c.decodeLossyInt(forKey: .idx, default: -1)
        status = c.decodeLossyString(forKey: .status)
        hist = (try? c.decode([String].self, forKey: .hist)) ?? []
        last = c.decodeLossyInt64(forKey: .last)
        logs = (try? c.decode([QagmMissionRcLog].self, forKey: .logs)) ?? []
    }
}

struct QagmMissionCsResponse: Decodable, Equatable, Sendable {
    var ok: Bool = false
    var playing: Bool = false
    var skippable: Bool = false
    var names: String = ""
    var reason: String = ""

    enum CodingKeys: String, CodingKey { case ok, playing, skippable, names, reason }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = c.decodeLossyBool(forKey: .ok)
        playing = c.decodeLossyBool(forKey: .playing)
        skippable = c.decodeLossyBool(forKey: .skippable)
        names = c.decodeLossyString(forKey: .names)
        reason = c.decodeLossyString(forKey: .reason)
    }
}

// MARK: - Presets, Teleport, Settings & Log DTOs

struct QagmComplexPreset: Codable, Identifiable, Equatable, Hashable, Sendable {
    var group: String
    var name: String
    var command: String
    var id: String { "\(group)||\(name)" }
}

struct QagmTeleportMap: Codable, Identifiable, Equatable, Hashable, Sendable {
    var name: String
    var mapId: Int
    var id: String { "\(name)||\(mapId)" }
}

struct QagmTeleportPoint: Codable, Identifiable, Equatable, Hashable, Sendable {
    var name: String
    var group: String = ""
    var mapId: Int
    var x: Double
    var y: Double
    var z: Double
    var id: String { "\(name)||\(mapId)||\(x)||\(y)||\(z)" }

    enum CodingKeys: String, CodingKey { case name, group, mapId, x, y, z }

    init(name: String, group: String = "", mapId: Int, x: Double, y: Double, z: Double) {
        self.name = name
        self.group = group
        self.mapId = mapId
        self.x = x
        self.y = y
        self.z = z
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = c.decodeLossyString(forKey: .name)
        group = c.decodeLossyString(forKey: .group)
        mapId = c.decodeLossyInt(forKey: .mapId)
        x = c.decodeLossyDouble(forKey: .x)
        y = c.decodeLossyDouble(forKey: .y)
        z = c.decodeLossyDouble(forKey: .z)
    }
}

struct QagmSettings: Codable, Equatable, Sendable {
    var bridgeURL: String = "http://127.0.0.1:8790"
    var shareServerURL: String = ""
    var alwaysOnTop: Bool = false
    var lastBuffTid: String = ""
    var lastBuffMs: String = "60000"
    var goapChestTid: String = ""
    var goapDragFirst: Bool = true
    var showLogDrawer: Bool = true

    enum CodingKeys: String, CodingKey {
        case bridgeURL, shareServerURL, alwaysOnTop, lastBuffTid, lastBuffMs, goapChestTid, goapDragFirst, showLogDrawer
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bridgeURL = c.decodeLossyString(forKey: .bridgeURL, default: "http://127.0.0.1:8790")
        shareServerURL = c.decodeLossyString(forKey: .shareServerURL)
        alwaysOnTop = c.decodeLossyBool(forKey: .alwaysOnTop)
        lastBuffTid = c.decodeLossyString(forKey: .lastBuffTid)
        lastBuffMs = c.decodeLossyString(forKey: .lastBuffMs, default: "60000")
        goapChestTid = c.decodeLossyString(forKey: .goapChestTid)
        goapDragFirst = c.decodeLossyBool(forKey: .goapDragFirst, default: true)
        showLogDrawer = c.decodeLossyBool(forKey: .showLogDrawer, default: true)
    }
}

struct QagmLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let time: String
    let kind: String
    let ok: Bool
    let command: String
    let message: String
}

// MARK: - Command & Preset Parsers

enum QagmCommandParser {
    static func parseMixedLines(_ raw: String) -> [(kind: String, command: String)] {
        var result: [(kind: String, command: String)] = []
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let low = line.lowercased()
            let clientPrefixes = ["client:", "[client]", "客户端:", "客户端："]
            let serverPrefixes = ["server:", "[server]", "服务器:", "服务器："]

            if let prefix = clientPrefixes.first(where: { low.hasPrefix($0) }) {
                let cmd = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cmd.isEmpty { result.append(("client", cmd)) }
            } else if let prefix = serverPrefixes.first(where: { low.hasPrefix($0) }) {
                let cmd = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cmd.isEmpty { result.append(("server", cmd)) }
            } else {
                result.append(("server", line))
            }
        }
        return result
    }

    static func parseTxtPresets(_ raw: String, fallbackGroup: String, fallbackName: String) -> [QagmComplexPreset] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [QagmComplexPreset] = []
        var curGroup = fallbackGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        var curName = ""
        var buffer: [String] = []
        var hasHeader = false

        func flush() {
            let cmd = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !cmd.isEmpty && !curName.isEmpty {
                out.append(QagmComplexPreset(
                    group: curGroup.isEmpty ? "默认分组" : curGroup,
                    name: curName,
                    command: cmd
                ))
            }
            buffer.removeAll()
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
                hasHeader = true
                flush()
                let header = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                if let slash = header.firstIndex(of: "/") {
                    curGroup = String(header[..<slash]).trimmingCharacters(in: .whitespacesAndNewlines)
                    curName = String(header[header.index(after: slash)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    curName = header
                }
            } else if !trimmed.isEmpty && !trimmed.hasPrefix("#") && !trimmed.hasPrefix("//") {
                buffer.append(trimmed)
            }
        }
        flush()

        if !hasHeader {
            let cmd = lines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
                .joined(separator: "\n")
            if !cmd.isEmpty {
                let g = curGroup.isEmpty ? "默认分组" : curGroup
                let n = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "导入预设" : fallbackName.trimmingCharacters(in: .whitespacesAndNewlines)
                return [QagmComplexPreset(group: g, name: n, command: cmd)]
            }
        }
        return out
    }

    static func encodeClientStringAttr(_ value: String) -> String {
        "b64:" + Data(value.utf8).base64EncodedString()
    }
}

// MARK: - Persistence & Zero-Leak Workspace Seeding

final class QagmDiskStore: @unchecked Sendable {
    let dirURL: URL
    private let settingsURL: URL
    private let presetsURL: URL
    private let mapsURL: URL
    private let pointsURL: URL
    private let accountsURL: URL
    private let logsDirURL: URL
    private var sessionLogURL: URL?
    private let lock = NSLock()

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    private let decoder = JSONDecoder()

    init(baseDir: URL? = nil) {
        let root: URL
        if let baseDir {
            root = baseDir
        } else {
            let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            root = appSup
                .appendingPathComponent("XYY_Mac_Helper", isDirectory: true)
                .appendingPathComponent("qagm", isDirectory: true)
        }
        self.dirURL = root
        self.settingsURL = root.appendingPathComponent("settings.json")
        self.presetsURL = root.appendingPathComponent("complex_presets.json")
        self.mapsURL = root.appendingPathComponent("teleport_maps.json")
        self.pointsURL = root.appendingPathComponent("teleport_points.json")
        self.accountsURL = root.appendingPathComponent("account_history.json")
        self.logsDirURL = root.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: logsDirURL, withIntermediateDirectories: true)
    }

    func loadSettings() -> QagmSettings {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: settingsURL),
              let s = try? decoder.decode(QagmSettings.self, from: data) else {
            return QagmSettings()
        }
        return s
    }

    func saveSettings(_ settings: QagmSettings) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? encoder.encode(settings) else { return }
        try? data.write(to: settingsURL, options: .atomic)
    }

    func loadPresets() -> [QagmComplexPreset] { loadJSON(presetsURL) ?? [] }
    func savePresets(_ items: [QagmComplexPreset]) { saveJSON(items, to: presetsURL) }

    func loadMaps() -> [QagmTeleportMap] { loadJSON(mapsURL) ?? [] }
    func saveMaps(_ items: [QagmTeleportMap]) { saveJSON(items, to: mapsURL) }

    func loadPoints() -> [QagmTeleportPoint] { loadJSON(pointsURL) ?? [] }
    func savePoints(_ items: [QagmTeleportPoint]) { saveJSON(items, to: pointsURL) }

    func loadAccounts() -> [String] { loadJSON(accountsURL) ?? [] }
    func saveAccounts(_ items: [String]) { saveJSON(Array(items.prefix(20)), to: accountsURL) }

    func recordAccount(_ accountId: String) -> [String] {
        let trimmed = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return loadAccounts() }
        var cur = loadAccounts().filter { $0 != trimmed }
        cur.insert(trimmed, at: 0)
        if cur.count > 20 { cur = Array(cur.prefix(20)) }
        saveAccounts(cur)
        return cur
    }

    func seedFromWorkspaceIfNeeded(workspaceRoot: String) {
        let ws = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return }
        let buildDir = URL(fileURLWithPath: ws).appendingPathComponent("client/dev/tools/qagm/Build", isDirectory: true)
        let fm = FileManager.default

        if !fm.fileExists(atPath: presetsURL.path) {
            let src = buildDir.appendingPathComponent("QAGMComplexPresets.json")
            if let items: [QagmComplexPreset] = loadJSON(src), !items.isEmpty {
                savePresets(items)
            }
        }
        if !fm.fileExists(atPath: mapsURL.path) {
            let src = buildDir.appendingPathComponent("QAGMTeleportMaps.json")
            if let items: [QagmTeleportMap] = loadJSON(src), !items.isEmpty {
                saveMaps(items)
            }
        }
        if !fm.fileExists(atPath: pointsURL.path) {
            let src = buildDir.appendingPathComponent("QAGMTeleportPoints.json")
            if let items: [QagmTeleportPoint] = loadJSON(src), !items.isEmpty {
                savePoints(items)
            }
        }
        if !fm.fileExists(atPath: accountsURL.path) {
            let src = buildDir.appendingPathComponent("QAGMAccountHistory.json")
            if let items: [String] = loadJSON(src), !items.isEmpty {
                saveAccounts(items)
            }
        }
    }

    func importAllFromWorkspace(workspaceRoot: String) -> (presets: Int, maps: Int, points: Int) {
        let ws = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return (0, 0, 0) }
        let buildDir = URL(fileURLWithPath: ws).appendingPathComponent("client/dev/tools/qagm/Build", isDirectory: true)
        var pCount = 0, mCount = 0, ptCount = 0
        if let items: [QagmComplexPreset] = loadJSON(buildDir.appendingPathComponent("QAGMComplexPresets.json")), !items.isEmpty {
            savePresets(items)
            pCount = items.count
        }
        if let items: [QagmTeleportMap] = loadJSON(buildDir.appendingPathComponent("QAGMTeleportMaps.json")), !items.isEmpty {
            saveMaps(items)
            mCount = items.count
        }
        if let items: [QagmTeleportPoint] = loadJSON(buildDir.appendingPathComponent("QAGMTeleportPoints.json")), !items.isEmpty {
            savePoints(items)
            ptCount = items.count
        }
        return (pCount, mCount, ptCount)
    }

    /// Reads team ShareServer URL dynamically from local P4 workspace without hardcoding LAN IPs in repo.
    func detectWorkspaceShareServerURL(workspaceRoot: String) -> String? {
        let ws = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return nil }
        let csPath = URL(fileURLWithPath: ws)
            .appendingPathComponent("client/dev/tools/qagm/WinExe/QAGMPanel.cs.txt")
        guard let text = try? String(contentsOf: csPath, encoding: .utf8) else { return nil }
        let pattern = #"UiFactory\.Input\("(http://[^"]+)"\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    /// Reads optional external fallback ShareServer URL (`share_url_external`) from workspace launcher/QAGM JSON without hardcoding IPs.
    func detectWorkspaceExternalShareServerURL(workspaceRoot: String) -> String? {
        let ws = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return nil }
        let candidates = [
            URL(fileURLWithPath: ws).appendingPathComponent("client/dev/tools/qagm/WinExe/qagm_config.json"),
            URL(fileURLWithPath: ws).appendingPathComponent("client/dev/tools/qagm/qagm_config.json"),
            URL(fileURLWithPath: ws).appendingPathComponent("client/dev/tools/qagm/WinExe/build/qagm_config.json"),
        ]
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ext = obj["share_url_external"] as? String else { continue }
            let trimmed = ext.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n\r"))
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
                return trimmed
            }
        }
        return nil
    }

    func currentSessionLogURL() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return sessionLogURL
    }

    func appendLog(_ entry: QagmLogEntry) {
        lock.lock()
        defer { lock.unlock() }
        if sessionLogURL == nil {
            let f = DateFormatter()
            f.dateFormat = "yy_MM_dd_HH_mm_ss"
            let url = logsDirURL.appendingPathComponent("login_\(f.string(from: Date())).log")
            sessionLogURL = url
            pruneOldLogsLocked()
        }
        guard let url = sessionLogURL else { return }
        let line = "[\(entry.time)] [\(entry.kind)] [\(entry.ok ? "OK" : "FAIL")] \(entry.command) // \(entry.message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            if let fh = try? FileHandle(forWritingTo: url) {
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
                try? fh.close()
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func pruneOldLogsLocked() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: logsDirURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let sorted = files.sorted {
            let da = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        if sorted.count > 20 {
            for old in sorted.dropFirst(20) {
                try? FileManager.default.removeItem(at: old)
            }
        }
    }

    private func loadJSON<T: Decodable>(_ url: URL) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    private func saveJSON<T: Encodable>(_ value: T, to url: URL) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - HTTP Clients (Proxy-Free Loopback & Intranet)

enum QagmError: LocalizedError {
    case message(String)
    case httpStatus(Int, String)
    case serverTimeUnsupported

    var errorDescription: String? {
        switch self {
        case .message(let m): return m
        case .httpStatus(let code, let m): return m.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(m)"
        case .serverTimeUnsupported: return "当前 Unity 客户端尚未实现 /server_time/resync"
        }
    }
}

final class QagmBridgeClient: @unchecked Sendable {
    private let session: URLSession
    private let probeSession: URLSession
    private let decoder = JSONDecoder()

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 6.0
        cfg.timeoutIntervalForResource = 8.0
        self.session = URLSession(configuration: cfg)

        let pcfg = URLSessionConfiguration.ephemeral
        pcfg.connectionProxyDictionary = [:]
        pcfg.timeoutIntervalForRequest = 1.2
        pcfg.timeoutIntervalForResource = 1.5
        self.probeSession = URLSession(configuration: pcfg)
    }

    static func normalizeBaseURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "http://127.0.0.1:8790" }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    func discoverBridge(preferredURL: String?) async -> (url: String, status: QagmBridgeStatus)? {
        var candidates: [String] = []
        if let preferredURL, !preferredURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append(Self.normalizeBaseURL(preferredURL))
        }

        // Check Unity Summer.QAGM/bridge.json in XDG & macOS Application Support
        let home = NSHomeDirectory()
        let bridgeFiles = [
            URL(fileURLWithPath: home).appendingPathComponent(".local/share/Summer.QAGM/bridge.json"),
            URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Summer.QAGM/bridge.json"),
        ]
        for file in bridgeFiles {
            if let data = try? Data(contentsOf: file),
               let info = try? decoder.decode(QagmBridgeFileInfo.self, from: data),
               info.port > 0 {
                let url = "http://127.0.0.1:\(info.port)"
                if !candidates.contains(url) { candidates.append(url) }
            }
        }

        for port in 8790...8799 {
            let url = "http://127.0.0.1:\(port)"
            if !candidates.contains(url) { candidates.append(url) }
        }

        for url in candidates {
            if let st = try? await getStatus(baseURL: url, probe: true), st.running {
                return (url, st)
            }
        }
        return nil
    }

    func getStatus(baseURL: String, probe: Bool = false) async throws -> QagmBridgeStatus {
        try await get(baseURL: baseURL, path: "/status", probe: probe)
    }

    func sendGm(baseURL: String, kind: String, command: String) async throws -> QagmGmResponse {
        let body: [String: Any] = ["kind": kind, "command": command]
        return try await post(baseURL: baseURL, path: "/gm", jsonBody: body)
    }

    func sendGmBatch(baseURL: String, kind: String, commands: [String]) async throws -> QagmGmResponse {
        let body: [String: Any] = ["kind": kind, "commands": commands]
        return try await post(baseURL: baseURL, path: "/gm_batch", jsonBody: body)
    }

    func getMonitor(baseURL: String, enable: Int? = nil, since: Int64? = nil) async throws -> QagmMonitorResponse {
        var qs: [String] = []
        if let enable { qs.append("enable=\(enable)") }
        if let since { qs.append("since=\(since)") }
        let suffix = qs.isEmpty ? "" : "?" + qs.joined(separator: "&")
        return try await get(baseURL: baseURL, path: "/monitor" + suffix)
    }

    func getLlmVerbs(baseURL: String, after: Int64) async throws -> QagmLlmVerbsResponse {
        try await get(baseURL: baseURL, path: "/llm/verbs?after=\(after)")
    }

    func controlLlmVerbs(baseURL: String, enabled: Int? = nil, clear: Int? = nil) async throws -> QagmLlmVerbsResponse {
        var qs: [String] = []
        if let enabled { qs.append("enabled=\(enabled)") }
        if let clear { qs.append("clear=\(clear)") }
        let suffix = qs.isEmpty ? "" : "?" + qs.joined(separator: "&")
        return try await get(baseURL: baseURL, path: "/llm/verbs/control" + suffix)
    }

    func getNpcTemplates(baseURL: String) async throws -> QagmNpcTemplateResponse {
        try await get(baseURL: baseURL, path: "/npc/templates")
    }

    func getNpcList(baseURL: String, filter: String, typeMask: Int = 17, includeUntyped: Int = 0) async throws -> QagmNpcListResponse {
        let f = Self.urlEncode(filter)
        return try await get(baseURL: baseURL, path: "/npc/list?filter=\(f)&typeMask=\(typeMask)&includeUntyped=\(includeUntyped)")
    }

    func getNpcDetail(baseURL: String, rid: String, attrOffset: Int = 0, attrLimit: Int = 50, attrFilter: String = "") async throws -> QagmNpcDetailResponse {
        let r = Self.urlEncode(rid)
        let f = Self.urlEncode(attrFilter)
        return try await get(baseURL: baseURL, path: "/npc/detail?rid=\(r)&attrOffset=\(attrOffset)&attrLimit=\(attrLimit)&attrFilter=\(f)")
    }

    func getNpcIntents(baseURL: String) async throws -> QagmKeyValueResponse {
        try await get(baseURL: baseURL, path: "/npc/intents")
    }

    func getNpcEntities(baseURL: String, maxDistance: Double = 0) async throws -> QagmEntityListResponse {
        try await get(baseURL: baseURL, path: "/npc/entities?maxDistance=\(maxDistance)")
    }

    func getCombatState(baseURL: String) async throws -> QagmCombatState {
        try await get(baseURL: baseURL, path: "/combat_state")
    }

    func getBattleState(baseURL: String, rid: String = "") async throws -> QagmBattleStateResponse {
        let q = rid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : "?rid=\(Self.urlEncode(rid))"
        return try await get(baseURL: baseURL, path: "/battle/state" + q)
    }

    func getInitPos(baseURL: String) async throws -> QagmInitPosResponse {
        try await get(baseURL: baseURL, path: "/init_pos")
    }

    func postInitPos(baseURL: String, action: String, mapId: Int = 0, x: Double = 0, y: Double = 0, z: Double = 0) async throws -> QagmInitPosResponse {
        let body: [String: Any] = ["action": action, "mapId": mapId, "x": x, "y": y, "z": z]
        return try await post(baseURL: baseURL, path: "/init_pos", jsonBody: body)
    }

    func resyncServerTime(baseURL: String) async throws -> QagmGmResponse {
        do {
            return try await post(baseURL: baseURL, path: "/server_time/resync", jsonBody: [:])
        } catch QagmError.httpStatus(404, _) {
            throw QagmError.serverTimeUnsupported
        }
    }

    // Mission Debug endpoints
    func getMissionList(baseURL: String, sig: String) async throws -> QagmMissionListResponse {
        try await get(baseURL: baseURL, path: "/mission/list?sig=\(Self.urlEncode(sig))")
    }

    func getMissionDetail(baseURL: String, gid: Int, rid: String) async throws -> QagmMissionDetailResponse {
        try await get(baseURL: baseURL, path: "/mission/detail?gid=\(gid)&rid=\(Self.urlEncode(rid))")
    }

    func getMissionEvents(baseURL: String, after: Int64) async throws -> QagmMissionEventsResponse {
        try await get(baseURL: baseURL, path: "/mission/events?after=\(after)")
    }

    func getMissionRc(baseURL: String, after: Int64) async throws -> QagmMissionRcResponse {
        try await get(baseURL: baseURL, path: "/mission/rc?after=\(after)")
    }

    func startMissionRc(baseURL: String, rid: String, step: Int, mode: String, index: Int? = nil) async throws -> QagmGmResponse {
        var path = "/mission/rc/start?rid=\(Self.urlEncode(rid))&step=\(step)&mode=\(Self.urlEncode(mode))"
        if let index { path += "&index=\(index)" }
        return try await post(baseURL: baseURL, path: path, jsonBody: nil)
    }

    func stopMissionRc(baseURL: String) async throws -> QagmGmResponse {
        try await post(baseURL: baseURL, path: "/mission/rc/stop", jsonBody: nil)
    }

    func clearMissionRc(baseURL: String) async throws -> QagmGmResponse {
        try await post(baseURL: baseURL, path: "/mission/rc/clear", jsonBody: nil)
    }

    func getMissionCs(baseURL: String) async throws -> QagmMissionCsResponse {
        try await get(baseURL: baseURL, path: "/mission/cs")
    }

    func skipMissionCs(baseURL: String) async throws -> QagmGmResponse {
        try await post(baseURL: baseURL, path: "/mission/cs/skip", jsonBody: nil)
    }

    // Core HTTP helpers
    private func get<T: Decodable>(baseURL: String, path: String, probe: Bool = false) async throws -> T {
        guard let url = URL(string: Self.normalizeBaseURL(baseURL) + path) else {
            throw QagmError.message("无效地址：\(baseURL)\(path)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let sess = probe ? probeSession : session
        let (data, resp) = try await sess.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 {
            throw QagmError.httpStatus(404, String(data: data, encoding: .utf8) ?? "")
        }
        if code >= 500 || code == 400 || code == 405 {
            if let gm = try? decoder.decode(T.self, from: data) { return gm }
            let txt = String(data: data, encoding: .utf8) ?? ""
            throw QagmError.httpStatus(code, String(txt.prefix(160)))
        }
        return try decoder.decode(T.self, from: data)
    }

    private func post<T: Decodable>(baseURL: String, path: String, jsonBody: [String: Any]?) async throws -> T {
        guard let url = URL(string: Self.normalizeBaseURL(baseURL) + path) else {
            throw QagmError.message("无效地址：\(baseURL)\(path)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let jsonBody {
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 404 {
            throw QagmError.httpStatus(404, String(data: data, encoding: .utf8) ?? "")
        }
        if let obj = try? decoder.decode(T.self, from: data) {
            return obj
        }
        let txt = String(data: data, encoding: .utf8) ?? ""
        throw QagmError.httpStatus(code, String(txt.prefix(160)))
    }

    static func urlEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=/?:@#% ")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

final class QagmShareClient: @unchecked Sendable {
    private let session: URLSession
    private let decoder = JSONDecoder()

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 6.0
        cfg.timeoutIntervalForResource = 8.0
        self.session = URLSession(configuration: cfg)
    }

    struct ItemsEnvelope<T: Decodable>: Decodable {
        var ok: Bool = false
        var items: [T] = []
        var error: String = ""

        enum CodingKeys: String, CodingKey { case ok, items, error }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ok = c.decodeLossyBool(forKey: .ok)
            items = (try? c.decode([T].self, forKey: .items)) ?? []
            error = c.decodeLossyString(forKey: .error)
        }
    }

    struct SimpleResponse: Decodable {
        var ok: Bool = false
        var error: String = ""
        enum CodingKeys: String, CodingKey { case ok, error }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ok = c.decodeLossyBool(forKey: .ok)
            error = c.decodeLossyString(forKey: .error)
        }
    }

    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "" }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") { s = "http://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func isPrivateLANHost(_ host: String?) -> Bool {
        guard let raw = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
            return false
        }
        if raw.hasPrefix("192.168.") || raw.hasPrefix("10.") || raw.hasPrefix("169.254.") || raw.hasSuffix(".local") {
            return true
        }
        let parts = raw.split(separator: ".")
        if parts.count == 4, parts[0] == "172", let b = Int(parts[1]), (16...31).contains(b) {
            return true
        }
        return false
    }

    private func performData(_ req: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: req)
        } catch let urlErr as URLError
            where (urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost)
            && Self.isPrivateLANHost(req.url?.host) {
            throw QagmError.message("macOS 本地网络权限拦截：请前往「系统设置 → 隐私与安全性 → 本地网络」开启 XYY_Mac_Helper（若刚重装请先关再开）")
        }
    }

    func testHealth(baseURL: String) async throws -> Bool {
        let base = Self.normalize(baseURL)
        guard !base.isEmpty, let url = URL(string: base + "/") else {
            throw QagmError.message("请先填写云端洞府（ShareServer）地址")
        }
        let (data, resp) = try await performData(URLRequest(url: url))
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code), !data.isEmpty else {
            throw QagmError.httpStatus(code, "洞府服务无响应")
        }
        return true
    }

    func fetchComplexPresets(baseURL: String) async throws -> [QagmComplexPreset] {
        let env: ItemsEnvelope<QagmComplexPreset> = try await request(baseURL: baseURL, method: "GET", path: "/api/complex_presets")
        return env.items
    }

    func pushComplexPreset(baseURL: String, preset: QagmComplexPreset) async throws {
        let body: [String: Any] = ["group": preset.group, "name": preset.name, "command": preset.command]
        let _: SimpleResponse = try await request(baseURL: baseURL, method: "POST", path: "/api/complex_presets", body: body)
    }

    func deleteComplexPreset(baseURL: String, group: String, name: String) async throws {
        let g = encodePathSeg(group)
        let n = encodePathSeg(name)
        let _: SimpleResponse = try await request(baseURL: baseURL, method: "DELETE", path: "/api/complex_presets/\(g)/\(n)")
    }

    func fetchTeleportMaps(baseURL: String) async throws -> [QagmTeleportMap] {
        let env: ItemsEnvelope<QagmTeleportMap> = try await request(baseURL: baseURL, method: "GET", path: "/api/teleport_maps")
        return env.items
    }

    func pushTeleportMap(baseURL: String, map: QagmTeleportMap) async throws {
        let body: [String: Any] = ["name": map.name, "mapId": map.mapId]
        let _: SimpleResponse = try await request(baseURL: baseURL, method: "POST", path: "/api/teleport_maps", body: body)
    }

    func deleteTeleportMap(baseURL: String, name: String) async throws {
        let _: SimpleResponse = try await request(baseURL: baseURL, method: "DELETE", path: "/api/teleport_maps/\(encodePathSeg(name))")
    }

    func fetchTeleportPoints(baseURL: String) async throws -> [QagmTeleportPoint] {
        let env: ItemsEnvelope<QagmTeleportPoint> = try await request(baseURL: baseURL, method: "GET", path: "/api/teleport_points")
        return env.items
    }

    func pushTeleportPoint(baseURL: String, point: QagmTeleportPoint) async throws {
        var body: [String: Any] = [
            "name": point.name,
            "mapId": point.mapId,
            "x": point.x,
            "y": point.y,
            "z": point.z,
        ]
        if !point.group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["group"] = point.group
        }
        let _: SimpleResponse = try await request(baseURL: baseURL, method: "POST", path: "/api/teleport_points", body: body)
    }

    func deleteTeleportPoint(baseURL: String, name: String) async throws {
        let _: SimpleResponse = try await request(baseURL: baseURL, method: "DELETE", path: "/api/teleport_points/\(encodePathSeg(name))")
    }

    private func encodePathSeg(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private func request<T: Decodable>(baseURL: String, method: String, path: String, body: [String: Any]? = nil) async throws -> T {
        let base = Self.normalize(baseURL)
        guard !base.isEmpty, let url = URL(string: base + path) else {
            throw QagmError.message("云端洞府地址未配置")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let body {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, resp) = try await performData(req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code >= 400 {
            let txt = String(data: data, encoding: .utf8) ?? ""
            throw QagmError.httpStatus(code, String(txt.prefix(160)))
        }
        return try decoder.decode(T.self, from: data)
    }
}

// MARK: - GOAP Action Definitions

struct QagmGoapField: Identifiable, Hashable, Sendable {
    let key: String
    let label: String
    let hint: String
    let required: Bool
    let defaultValue: String
    var id: String { key }
}

enum QagmGoapMode: String, Sendable {
    case directIntentKv // editor_ai_instruct_unit_kv
    case goapAction     // goap_action
    case gatherHerb     // create_trigger_entity -> /npc/entities -> editor_ai_instruct_unit_kv or goap_action
    case customGoap     // custom action name + extra kv
}

struct QagmGoapActionDef: Identifiable, Hashable, Sendable {
    let name: String
    let display: String
    let executorTid: Int
    let desc: String
    let mode: QagmGoapMode
    let fields: [QagmGoapField]
    var id: String { name }
}

enum QagmGoapCatalog {
    static let all: [QagmGoapActionDef] = [
        QagmGoapActionDef(
            name: "act_use_pill",
            display: "服用回血丹",
            executorTid: 108,
            desc: "先发回血丹（unit_add_item），再通过 editor_ai_instruct_unit_kv 下发 medicine=丹药tid",
            mode: .directIntentKv,
            fields: [
                QagmGoapField(key: "pill", label: "medicine 丹药 tid", hint: "丹药道具 tid", required: true, defaultValue: "4030022"),
                QagmGoapField(key: "give_num", label: "先发放数量", hint: "0=不发放", required: false, defaultValue: "1"),
            ]
        ),
        QagmGoapActionDef(
            name: "act_meditate",
            display: "打坐",
            executorTid: 107,
            desc: "意图直下发：无私有参数",
            mode: .directIntentKv,
            fields: []
        ),
        QagmGoapActionDef(
            name: "act_alchemy",
            display: "炼丹",
            executorTid: 117,
            desc: "可先学丹方并补发药材，再下发 formula_tid + item_num",
            mode: .directIntentKv,
            fields: [
                QagmGoapField(key: "formula", label: "formula_tid 丹方", hint: "丹方 tid", required: true, defaultValue: "4430024"),
                QagmGoapField(key: "item_num", label: "炼制数量", hint: "默认 1", required: false, defaultValue: "1"),
                QagmGoapField(key: "materials", label: "先发药材", hint: "tid:数量,tid:数量；留空不发放", required: false, defaultValue: ""),
                QagmGoapField(key: "learn", label: "先学丹方", hint: "1=学习，0=跳过", required: false, defaultValue: "1"),
            ]
        ),
        QagmGoapActionDef(
            name: "act_shop_buy",
            display: "商店购买",
            executorTid: 341,
            desc: "可先加货币，再下发 shopID + item_tid",
            mode: .directIntentKv,
            fields: [
                QagmGoapField(key: "shopID", label: "商店 ID", hint: "商店配置 ID", required: true, defaultValue: "14"),
                QagmGoapField(key: "item", label: "道具 tid", hint: "商店可购道具 tid", required: true, defaultValue: "4030022"),
                QagmGoapField(key: "money_type", label: "币种", hint: "默认 1", required: false, defaultValue: "1"),
                QagmGoapField(key: "money_num", label: "先加货币数", hint: "0=不加", required: false, defaultValue: "10000"),
            ]
        ),
        QagmGoapActionDef(
            name: "act_sell_yaodan",
            display: "出售妖丹",
            executorTid: 337,
            desc: "先发妖丹道具，再下发 item_tid 前往商店出售",
            mode: .directIntentKv,
            fields: [
                QagmGoapField(key: "yaodan", label: "妖丹 tid", hint: "妖丹道具 tid", required: true, defaultValue: "219102"),
                QagmGoapField(key: "give_num", label: "先发放数量", hint: "0=不发放", required: false, defaultValue: "1"),
            ]
        ),
        QagmGoapActionDef(
            name: "act_tingqu",
            display: "听曲",
            executorTid: 567,
            desc: "意图直下发：无私有参数",
            mode: .directIntentKv,
            fields: []
        ),
        QagmGoapActionDef(
            name: "act_xianguang",
            display: "闲逛",
            executorTid: 568,
            desc: "意图直下发：无私有参数",
            mode: .directIntentKv,
            fields: []
        ),
        QagmGoapActionDef(
            name: "act_gather_mat0",
            display: "采集主药",
            executorTid: 565,
            desc: "mat0 留空时先 create_trigger_entity 并在 /npc/entities 观测到新物件 rid 后直下发；填写时走 goap_action",
            mode: .gatherHerb,
            fields: [
                QagmGoapField(key: "mat", label: "药材 tid (可选)", hint: "留空=生成物件直下发；填写=goap_action", required: false, defaultValue: ""),
                QagmGoapField(key: "herb_tid", label: "采集物件 tid", hint: "物件资源 tid", required: true, defaultValue: "20072006"),
                QagmGoapField(key: "source", label: "指定 source rid/tid", hint: "仅填药材 tid 时用", required: false, defaultValue: ""),
            ]
        ),
        QagmGoapActionDef(
            name: "act_gather_mat1",
            display: "采集辅药 1",
            executorTid: 565,
            desc: "同采集主药，mat1 留空时先创建采集物件后下发执行器 565",
            mode: .gatherHerb,
            fields: [
                QagmGoapField(key: "mat", label: "药材 tid (可选)", hint: "留空=生成物件直下发；填写=goap_action", required: false, defaultValue: ""),
                QagmGoapField(key: "herb_tid", label: "采集物件 tid", hint: "物件资源 tid", required: true, defaultValue: "20072006"),
                QagmGoapField(key: "source", label: "指定 source rid/tid", hint: "仅填药材 tid 时用", required: false, defaultValue: ""),
            ]
        ),
        QagmGoapActionDef(
            name: "act_gather_mat2",
            display: "采集辅药 2",
            executorTid: 565,
            desc: "同采集主药，mat2 留空时先创建采集物件后下发执行器 565",
            mode: .gatherHerb,
            fields: [
                QagmGoapField(key: "mat", label: "药材 tid (可选)", hint: "留空=生成物件直下发；填写=goap_action", required: false, defaultValue: ""),
                QagmGoapField(key: "herb_tid", label: "采集物件 tid", hint: "物件资源 tid", required: true, defaultValue: "20072006"),
                QagmGoapField(key: "source", label: "指定 source rid/tid", hint: "仅填药材 tid 时用", required: false, defaultValue: ""),
            ]
        ),
        QagmGoapActionDef(
            name: "custom_goap",
            display: "自定义 GOAP / 执行器",
            executorTid: 0,
            desc: "直接下发 goap_action <npc_rid> <action> [槽位=值 ...]，覆盖 ResGoapAction 全量动作",
            mode: .customGoap,
            fields: [
                QagmGoapField(key: "action_name", label: "Action 名称", hint: "如 act_hunt_yaodan / act_eat", required: true, defaultValue: ""),
                QagmGoapField(key: "kv_args", label: "附加槽位参数", hint: "例如 home_loc=1001（空格分隔）", required: false, defaultValue: ""),
            ]
        ),
    ]
}

// MARK: - Observable Store

@MainActor
final class QagmStore: ObservableObject {
    @Published var settings: QagmSettings
    @Published var bridgeURL: String
    @Published var shareURL: String
    @Published var status: QagmBridgeStatus?
    @Published var isConnected: Bool = false
    @Published var isProbing: Bool = false
    @Published var shareOnline: Bool? = nil

    // Notice banner (QAGM UX: never grey out buttons silently; surface 4s inline feedback)
    @Published var noticeMessage: String? = nil
    @Published var noticeIsError: Bool = false
    private var noticeTask: Task<Void, Never>?

    // Logs
    @Published var logs: [QagmLogEntry] = []

    // Cached presets / teleport / history
    @Published var complexPresets: [QagmComplexPreset] = []
    @Published var teleportMaps: [QagmTeleportMap] = []
    @Published var teleportPoints: [QagmTeleportPoint] = []
    @Published var accountHistory: [String] = []

    // Combat & Battle state
    @Published var combatState = QagmCombatState()
    @Published var noCooldownOn = false
    @Published var combatSyncedAt: Date? = nil
    @Published var battleStates: [QagmBattleStateItem] = []

    // Init Pos
    @Published var initPos: QagmInitPosResponse? = nil

    // Live Streams
    @Published var monitorItems: [QagmMonitorItem] = []
    @Published var monitorRunning: Bool = false
    @Published var monitorLastSeq: Int64 = 0

    @Published var llmVerbs: [QagmLlmVerbItem] = []
    @Published var llmPaused: Bool = false
    @Published var llmLastSeq: Int64 = 0

    @Published var entities: [QagmEntityItem] = []
    @Published var entitiesAutoRefresh: Bool = false

    // NPC Debugger
    @Published var npcTemplates: [QagmNpcTemplate] = []
    @Published var npcDetail: QagmNpcDetailResponse? = nil
    @Published var npcIntents: [QagmKeyValue] = []
    @Published var goapBusy: Bool = false
    @Published var goapStatusText: String = ""

    // Mission Debugger
    @Published var missionList: QagmMissionListResponse? = nil
    @Published var missionDetail: QagmMissionDetailResponse? = nil
    @Published var missionEvents: [QagmMissionEvent] = []
    @Published var missionRc = QagmMissionRcResponse()
    @Published var missionCs = QagmMissionCsResponse()
    @Published var missionPaused: Bool = false
    @Published var missionSelectedKey: String = ""

    // Combat Readback Hardening & Sub-controllers
    @Published var combatStateLoaded: Bool = false
    @Published var combatStatusHint: String = "未读取客户端状态"
    @Published var combatStatusIsWarning: Bool = false

    let disk: QagmDiskStore
    let bridge = QagmBridgeClient()
    let share = QagmShareClient()
    let catalogStore = QagmCatalogStore()
    let missionAutoRun = QagmMissionAutoRunController()

    private var externalShareURL: String = ""
    private var lastCombatBridgeURL: String = ""

    private var heartbeatTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?
    private var llmTask: Task<Void, Never>?
    private var entityTask: Task<Void, Never>?
    private var missionTask: Task<Void, Never>?
    private var missionListSig: String = ""
    private var missionEventAfter: Int64 = 0
    private var missionEventBoot: String = ""
    private var missionRcAfter: Int64 = 0
    private var missionRcBoot: String = ""
    private var serverTimeResyncUnsupported = false
    private var seededOnce = false

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    init(disk: QagmDiskStore = QagmDiskStore()) {
        self.disk = disk
        let s = disk.loadSettings()
        self.settings = s
        self.bridgeURL = s.bridgeURL
        self.shareURL = s.shareServerURL
        self.complexPresets = disk.loadPresets()
        self.teleportMaps = disk.loadMaps()
        self.teleportPoints = disk.loadPoints()
        self.accountHistory = disk.loadAccounts()
    }

    func seedWorkspaceContextIfNeeded(workspaceRoot: String) {
        guard !seededOnce else { return }
        let ws = workspaceRoot.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ws.isEmpty else { return }
        seededOnce = true

        disk.seedFromWorkspaceIfNeeded(workspaceRoot: ws)
        if complexPresets.isEmpty { complexPresets = disk.loadPresets() }
        if teleportMaps.isEmpty { teleportMaps = disk.loadMaps() }
        if teleportPoints.isEmpty { teleportPoints = disk.loadPoints() }
        if accountHistory.isEmpty { accountHistory = disk.loadAccounts() }

        if shareURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let detected = disk.detectWorkspaceShareServerURL(workspaceRoot: ws) {
            shareURL = detected
            settings.shareServerURL = detected
            disk.saveSettings(settings)
        }
        if let ext = disk.detectWorkspaceExternalShareServerURL(workspaceRoot: ws) {
            externalShareURL = ext
        }
        catalogStore.configureWorkspace(ws)
        lastCombatBridgeURL = QagmBridgeClient.normalizeBaseURL(bridgeURL)
    }

    func importFromWorkspace(workspaceRoot: String) {
        let res = disk.importAllFromWorkspace(workspaceRoot: workspaceRoot)
        complexPresets = disk.loadPresets()
        teleportMaps = disk.loadMaps()
        teleportPoints = disk.loadPoints()
        if shareURL.isEmpty, let detected = disk.detectWorkspaceShareServerURL(workspaceRoot: workspaceRoot) {
            shareURL = detected
            saveSettings()
        }
        if let ext = disk.detectWorkspaceExternalShareServerURL(workspaceRoot: workspaceRoot) {
            externalShareURL = ext
        }
        catalogStore.configureWorkspace(workspaceRoot)
        showNotice("已从工作区导入：预设 \(res.presets) 条、地图 \(res.maps) 条、点位 \(res.points) 条", isError: false)
    }

    func saveSettings() {
        let normBridge = QagmBridgeClient.normalizeBaseURL(bridgeURL)
        if !lastCombatBridgeURL.isEmpty && lastCombatBridgeURL != normBridge {
            combatState = QagmCombatState()
            combatStateLoaded = false
            combatSyncedAt = nil
            combatStatusHint = "地址已变化，请刷新状态"
            combatStatusIsWarning = true
        }
        lastCombatBridgeURL = normBridge
        settings.bridgeURL = normBridge
        settings.shareServerURL = QagmShareClient.normalize(shareURL)
        bridgeURL = settings.bridgeURL
        shareURL = settings.shareServerURL
        disk.saveSettings(settings)
        catalogStore.updateSceneKey(bridgeURL: bridgeURL, status: status)
    }

    // MARK: Notice & Logging

    func showNotice(_ message: String, isError: Bool) {
        noticeMessage = message
        noticeIsError = isError
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled {
                self?.noticeMessage = nil
            }
        }
    }

    func appendLog(kind: String, ok: Bool, command: String, message: String) {
        let entry = QagmLogEntry(
            time: Self.timeFmt.string(from: Date()),
            kind: kind,
            ok: ok,
            command: command,
            message: message
        )
        logs.append(entry)
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
        disk.appendLog(entry)
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: Connection & Heartbeat

    func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            guard let self else { return }
            await self.probeBridge(autoDiscover: true, silent: true)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if Task.isCancelled { break }
                await self.refreshStatus(silent: true)
            }
        }
    }

    func stopAllPolling() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopMonitorPolling()
        stopLlmPolling()
        stopEntityPolling()
        stopMissionPolling()
    }

    func probeBridge(autoDiscover: Bool = true, silent: Bool = false) async {
        guard !isProbing else { return }
        isProbing = true
        defer { isProbing = false }

        if autoDiscover {
            if let found = await bridge.discoverBridge(preferredURL: bridgeURL) {
                bridgeURL = found.url
                status = found.status
                isConnected = found.status.running
                saveSettings()
                if !silent {
                    showNotice("已连接 Unity 桥接：\(found.url)", isError: false)
                }
                return
            }
        } else {
            let norm = QagmBridgeClient.normalizeBaseURL(bridgeURL)
            if let st = try? await bridge.getStatus(baseURL: norm, probe: true), st.running {
                bridgeURL = norm
                status = st
                isConnected = true
                catalogStore.updateSceneKey(bridgeURL: norm, status: st)
                saveSettings()
                if !silent { showNotice("桥接连接正常：\(norm)", isError: false) }
                return
            }
        }

        status = nil
        isConnected = false
        catalogStore.updateSceneKey(bridgeURL: bridgeURL, status: nil)
        if !silent {
            showNotice("未检测到 Unity QAGM 桥接（本机 8790–8799 无监听；请切回 Unity 点一次 Play 或刷新脚本域后再探测）", isError: true)
        }
    }

    func refreshStatus(silent: Bool = true) async {
        do {
            let st = try await bridge.getStatus(baseURL: bridgeURL, probe: silent)
            status = st
            isConnected = st.running
            catalogStore.updateSceneKey(bridgeURL: bridgeURL, status: st)
        } catch {
            if let found = await bridge.discoverBridge(preferredURL: bridgeURL) {
                bridgeURL = found.url
                status = found.status
                isConnected = found.status.running
                catalogStore.updateSceneKey(bridgeURL: found.url, status: found.status)
                saveSettings()
            } else {
                status = nil
                isConnected = false
                catalogStore.updateSceneKey(bridgeURL: bridgeURL, status: nil)
            }
        }
    }

    // MARK: GM Execution

    @discardableResult
    func sendSingleGm(kind: String, command: String, silentSuccess: Bool = false) async -> Bool {
        let cmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else {
            showNotice("指令不能为空", isError: true)
            return false
        }
        var ready = isConnected
        if !ready {
            ready = (try? await bridge.getStatus(baseURL: bridgeURL, probe: true).running) == true
        }
        guard ready else {
            showNotice("请先探查并连接 Unity QAGM 桥接", isError: true)
            appendLog(kind: kind, ok: false, command: cmd, message: "未连接桥接")
            return false
        }

        do {
            let resp = try await bridge.sendGm(baseURL: bridgeURL, kind: kind, command: cmd)
            let ok = resp.ok && resp.failCount == 0
            let note = ok
                ? (kind == "server" ? "已提交，结果以服务器为准" : "已执行")
                : resp.effectiveError
            appendLog(kind: kind, ok: ok, command: cmd, message: note)
            if ok {
                if !silentSuccess { showNotice("\(kind == "server" ? "服务器" : "客户端") GM \(note)", isError: false) }
                Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(250))
                    await self?.refreshStatus(silent: true)
                }
            } else {
                showNotice(resp.effectiveError, isError: true)
            }
            return ok
        } catch {
            appendLog(kind: kind, ok: false, command: cmd, message: error.localizedDescription)
            showNotice("发送失败：\(error.localizedDescription)", isError: true)
            return false
        }
    }

    /// 战斗属性修改强校验（CL 252198）：下发前实时复核 /status，防止切号/重连后误写到其他角色。
    @discardableResult
    func sendBattleAttrGuarded(attr: QagmBattleAttribute, value: Int32, expectedRoleRid: String) async -> Bool {
        let cmd = "set_battle_attr \(attr.id) \(value)"
        let addr = QagmBridgeClient.normalizeBaseURL(bridgeURL)
        do {
            let fresh = try await bridge.getStatus(baseURL: addr, probe: false)
            guard fresh.isConnected, !fresh.roleRid.isEmpty, fresh.roleRid == expectedRoleRid else {
                let msg = "连接或当前角色已变化（期望 RID \(expectedRoleRid)，实际 \(fresh.roleRid.isEmpty ? "离线" : fresh.roleRid)），未发送属性指令"
                appendLog(kind: "server", ok: false, command: cmd, message: msg)
                showNotice(msg, isError: true)
                return false
            }
            return await sendSingleGm(kind: "server", command: cmd)
        } catch {
            let msg = "下发前核验 /status 失败，已取消发送：\(error.localizedDescription)"
            appendLog(kind: "server", ok: false, command: cmd, message: msg)
            showNotice(msg, isError: true)
            return false
        }
    }

    /// 客户端战斗开关/倍率强回读校验（CL 252198）：下发后立刻回读 /combat_state 核对真实值与目标值一致。
    @discardableResult
    func sendCombatClientVerified(field: String, expected: Double, command: String) async -> Bool {
        let addr = QagmBridgeClient.normalizeBaseURL(bridgeURL)
        combatStatusHint = "正在提交 · \(command)"
        combatStatusIsWarning = false
        do {
            let resp = try await bridge.sendGm(baseURL: addr, kind: "client", command: command)
            guard resp.ok && resp.failCount == 0 else {
                let err = resp.effectiveError
                combatStatusHint = "未确认 · \(err)"
                combatStatusIsWarning = true
                appendLog(kind: "client", ok: false, command: command, message: err)
                showNotice(err, isError: true)
                return false
            }
            let st = try await bridge.getCombatState(baseURL: addr)
            combatState = st
            combatStateLoaded = st.ok
            combatSyncedAt = Date()
            guard let actual = st.numericValue(for: field) else {
                let msg = "已发送，但客户端未返回字段 \(field)，请核对游戏版本"
                combatStatusHint = msg
                combatStatusIsWarning = true
                appendLog(kind: "client", ok: false, command: command, message: msg)
                showNotice(msg, isError: true)
                return false
            }
            if abs(actual - expected) > 1e-4 {
                let msg = "回读偏差：请求 \(expected)，客户端回读 \(actual)"
                combatStatusHint = msg
                combatStatusIsWarning = true
                appendLog(kind: "client", ok: false, command: command, message: msg)
                showNotice(msg, isError: true)
                return false
            }
            let okMsg = "客户端已确认 · \(command)"
            combatStatusHint = okMsg
            combatStatusIsWarning = false
            appendLog(kind: "client", ok: true, command: command, message: okMsg)
            return true
        } catch {
            let msg = "回读确认失败：\(error.localizedDescription)"
            combatStatusHint = msg
            combatStatusIsWarning = true
            appendLog(kind: "client", ok: false, command: command, message: msg)
            showNotice(msg, isError: true)
            return false
        }
    }

    func sendMixedBatch(_ rawText: String) async -> (ok: Int, fail: Int) {
        let lines = QagmCommandParser.parseMixedLines(rawText)
        guard !lines.isEmpty else {
            showNotice("复合指令内容为空", isError: true)
            return (0, 0)
        }
        var okCount = 0
        var failCount = 0
        var abortedByConnection = false

        for item in lines {
            if abortedByConnection {
                failCount += 1
                appendLog(kind: item.kind, ok: false, command: item.command, message: "前序请求连接异常，未发送")
                continue
            }
            do {
                let resp = try await bridge.sendGm(baseURL: bridgeURL, kind: item.kind, command: item.command)
                if resp.ok && resp.failCount == 0 {
                    okCount += 1
                    appendLog(kind: item.kind, ok: true, command: item.command, message: item.kind == "server" ? "已提交，结果以服务器为准" : "已执行")
                } else {
                    failCount += 1
                    appendLog(kind: item.kind, ok: false, command: item.command, message: resp.effectiveError)
                }
            } catch {
                failCount += 1
                abortedByConnection = true
                appendLog(kind: item.kind, ok: false, command: item.command, message: "连接异常：\(error.localizedDescription)")
            }
        }
        await refreshStatus(silent: true)
        showNotice("复合指令执行完成：成功 \(okCount) 条，失败 \(failCount) 条", isError: failCount > 0)
        return (okCount, failCount)
    }

    // MARK: ShareServer Sync (with silent share_url_external fallback)

    private func withShareFallback<T>(_ work: (String) async throws -> T) async throws -> T {
        do {
            return try await work(shareURL)
        } catch let firstErr {
            let ext = QagmShareClient.normalize(externalShareURL)
            guard !ext.isEmpty, ext != QagmShareClient.normalize(shareURL) else { throw firstErr }
            let result = try await work(ext)
            shareURL = ext
            settings.shareServerURL = ext
            disk.saveSettings(settings)
            appendLog(kind: "share", ok: true, command: "fallback", message: "主地址不可达，已静默切换至外网备用地址 \(ext)")
            return result
        }
    }

    func testShareServer() async {
        saveSettings()
        do {
            _ = try await withShareFallback { url in try await self.share.testHealth(baseURL: url) }
            shareOnline = true
            showNotice("云端洞府连接正常：\(shareURL)", isError: false)
        } catch {
            shareOnline = false
            showNotice("云端洞府连接失败：\(error.localizedDescription)", isError: true)
        }
    }

    func refreshComplexPresetsFromCloud() async {
        do {
            let items = try await withShareFallback { url in try await self.share.fetchComplexPresets(baseURL: url) }
            complexPresets = items
            disk.savePresets(items)
            shareOnline = true
            showNotice("已从云端刷新复合预设（\(items.count) 条）", isError: false)
        } catch {
            shareOnline = false
            showNotice("刷新云端预设失败：\(error.localizedDescription)", isError: true)
        }
    }

    func saveAndPushComplexPreset(_ preset: QagmComplexPreset, toCloud: Bool) async {
        var next = complexPresets
        if let idx = next.firstIndex(where: { $0.group == preset.group && $0.name == preset.name }) {
            next[idx] = preset
        } else {
            next.append(preset)
        }
        complexPresets = next
        disk.savePresets(next)
        guard toCloud, !shareURL.isEmpty else {
            showNotice("已保存预设至本地", isError: false)
            return
        }
        do {
            try await share.pushComplexPreset(baseURL: shareURL, preset: preset)
            shareOnline = true
            showNotice("已保存并推送预设至云端：\(preset.group) / \(preset.name)", isError: false)
        } catch {
            shareOnline = false
            showNotice("本地已保存，但推送云端失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteComplexPreset(_ preset: QagmComplexPreset) async {
        complexPresets.removeAll { $0.group == preset.group && $0.name == preset.name }
        disk.savePresets(complexPresets)
        if !shareURL.isEmpty {
            try? await share.deleteComplexPreset(baseURL: shareURL, group: preset.group, name: preset.name)
        }
        showNotice("已删除预设：\(preset.name)", isError: false)
    }

    func refreshTeleportMapsFromCloud() async {
        do {
            let items = try await share.fetchTeleportMaps(baseURL: shareURL)
            teleportMaps = items
            disk.saveMaps(items)
            shareOnline = true
            showNotice("已同步云端传送地图（\(items.count) 条）", isError: false)
        } catch {
            shareOnline = false
            showNotice("刷新地图失败：\(error.localizedDescription)", isError: true)
        }
    }

    func pushTeleportMap(_ map: QagmTeleportMap) async {
        var next = teleportMaps
        if let idx = next.firstIndex(where: { $0.name == map.name }) {
            next[idx] = map
        } else {
            next.append(map)
        }
        teleportMaps = next
        disk.saveMaps(next)
        do {
            try await share.pushTeleportMap(baseURL: shareURL, map: map)
            shareOnline = true
            showNotice("已推送地图到云端：\(map.name) (\(map.mapId))", isError: false)
        } catch {
            shareOnline = false
            showNotice("本地已保存，但推送云端失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteTeleportMap(_ map: QagmTeleportMap) async {
        teleportMaps.removeAll { $0.name == map.name }
        disk.saveMaps(teleportMaps)
        if !shareURL.isEmpty {
            try? await share.deleteTeleportMap(baseURL: shareURL, name: map.name)
        }
        showNotice("已删除地图：\(map.name)", isError: false)
    }

    func refreshTeleportPointsFromCloud() async {
        do {
            let remote = try await share.fetchTeleportPoints(baseURL: shareURL)
            let localByName = Dictionary(teleportPoints.map { ($0.name, $0.group) }, uniquingKeysWith: { a, _ in a })
            let merged = remote.map { pt -> QagmTeleportPoint in
                var p = pt
                if p.group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let lg = localByName[pt.name], !lg.isEmpty {
                    p.group = lg
                }
                return p
            }
            teleportPoints = merged
            disk.savePoints(merged)
            shareOnline = true
            showNotice("已同步云端传送点位（\(merged.count) 条）", isError: false)
        } catch {
            shareOnline = false
            showNotice("刷新点位失败：\(error.localizedDescription)", isError: true)
        }
    }

    func pushTeleportPoint(_ point: QagmTeleportPoint) async {
        guard point.mapId > 0 else {
            showNotice("当前 MapId 无效（\(point.mapId)），不能推送点位", isError: true)
            return
        }
        guard !(abs(point.x) < 1e-5 && abs(point.y) < 1e-5 && abs(point.z) < 1e-5) else {
            showNotice("坐标不能为 (0, 0, 0)", isError: true)
            return
        }
        var next = teleportPoints
        if let idx = next.firstIndex(where: { $0.name == point.name }) {
            next[idx] = point
        } else {
            next.append(point)
        }
        teleportPoints = next
        disk.savePoints(next)
        do {
            try await share.pushTeleportPoint(baseURL: shareURL, point: point)
            shareOnline = true
            showNotice("已推送点位到云端：\(point.name)", isError: false)
        } catch {
            shareOnline = false
            showNotice("本地已保存，但推送云端失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteTeleportPoint(_ point: QagmTeleportPoint) async {
        teleportPoints.removeAll { $0.name == point.name }
        disk.savePoints(teleportPoints)
        if !shareURL.isEmpty {
            try? await share.deleteTeleportPoint(baseURL: shareURL, name: point.name)
        }
        showNotice("已删除点位：\(point.name)", isError: false)
    }

    // MARK: Combat & Battle State

    func syncCombatState() async {
        guard isConnected else {
            combatStateLoaded = false
            combatStatusHint = "状态未知 · 未连接客户端"
            combatStatusIsWarning = true
            return
        }
        do {
            let st = try await bridge.getCombatState(baseURL: bridgeURL)
            combatState = st
            combatStateLoaded = st.ok
            combatSyncedAt = Date()
            combatStatusHint = st.ok ? "已读取客户端状态 · \(Self.timeFmt.string(from: Date()))" : "状态未知 · 客户端返回 ok=false"
            combatStatusIsWarning = !st.ok
        } catch {
            combatState = QagmCombatState()
            combatStateLoaded = false
            combatStatusHint = "状态未知 · \(error.localizedDescription)"
            combatStatusIsWarning = true
        }
    }

    func refreshBattleState(rid: String = "") async {
        guard isConnected else {
            showNotice("请先连接 Unity 桥接", isError: true)
            return
        }
        do {
            let res = try await bridge.getBattleState(baseURL: bridgeURL, rid: rid)
            battleStates = res.items
            if !res.ok && !res.error.isEmpty {
                showNotice(res.error, isError: true)
            }
        } catch {
            showNotice("查询 /battle/state 失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: Account / Server Time / Init Pos

    func loginAccount(_ accountId: String) async {
        let trimmed = accountId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 12 else {
            showNotice("请输入 1~12 位账号 ID", isError: true)
            return
        }
        await refreshStatus(silent: true)
        if status?.isLoggedIn == true {
            showNotice("当前已有角色登录（\(status?.roleName ?? "")），请先点击「登出」再切换账号", isError: true)
            return
        }
        if await sendSingleGm(kind: "client", command: "loginwithaccount \(trimmed)") {
            accountHistory = disk.recordAccount(trimmed)
        }
    }

    func fastForwardServerTime(command: String) async {
        let ok = await sendSingleGm(kind: "server", command: command, silentSuccess: true)
        guard ok else { return }
        try? await Task.sleep(for: .milliseconds(800))
        if !serverTimeResyncUnsupported {
            do {
                _ = try await bridge.resyncServerTime(baseURL: bridgeURL)
            } catch QagmError.serverTimeUnsupported {
                serverTimeResyncUnsupported = true
            } catch {
                // Non-fatal
            }
        }
        await refreshStatus(silent: true)
        showNotice("服务器时间已调整并同步", isError: false)
    }

    func refreshInitPos() async {
        do {
            let res = try await bridge.getInitPos(baseURL: bridgeURL)
            initPos = res
            if !res.ok && !res.error.isEmpty {
                showNotice(res.error, isError: true)
            }
        } catch {
            showNotice("读取 /init_pos 失败：\(error.localizedDescription)", isError: true)
        }
    }

    func saveInitPos(mapId: Int, x: Double, y: Double, z: Double) async {
        do {
            let res = try await bridge.postInitPos(baseURL: bridgeURL, action: "save", mapId: mapId, x: x, y: y, z: z)
            initPos = res
            showNotice(res.ok ? "已保存初始化位置" : res.error, isError: !res.ok)
        } catch {
            showNotice("保存初始化位置失败：\(error.localizedDescription)", isError: true)
        }
    }

    func clearInitPos() async {
        do {
            let res = try await bridge.postInitPos(baseURL: bridgeURL, action: "clear")
            initPos = res
            showNotice(res.ok ? "已清除初始化位置" : res.error, isError: !res.ok)
        } catch {
            showNotice("清除初始化位置失败：\(error.localizedDescription)", isError: true)
        }
    }

    // MARK: Live Monitor / LLM Verbs / Entities Polling

    func startMonitor() {
        monitorTask?.cancel()
        monitorRunning = true
        monitorItems.removeAll()
        monitorLastSeq = 0
        monitorTask = Task { [weak self] in
            guard let self else { return }
            _ = try? await bridge.getMonitor(baseURL: bridgeURL, enable: 1, since: 0)
            while !Task.isCancelled && monitorRunning {
                if let res = try? await bridge.getMonitor(baseURL: bridgeURL, enable: nil, since: monitorLastSeq), res.ok {
                    if !res.items.isEmpty {
                        monitorItems.append(contentsOf: res.items)
                        if monitorItems.count > 500 {
                            monitorItems.removeFirst(monitorItems.count - 500)
                        }
                    }
                    monitorLastSeq = max(monitorLastSeq, res.lastSeq)
                }
                try? await Task.sleep(for: .milliseconds(800))
            }
        }
    }

    func stopMonitorPolling() {
        let wasRunning = monitorRunning
        monitorRunning = false
        monitorTask?.cancel()
        monitorTask = nil
        if wasRunning && isConnected {
            let url = bridgeURL
            let cli = bridge
            Task.detached { _ = try? await cli.getMonitor(baseURL: url, enable: 0, since: nil) }
        }
    }

    func startLlmPolling() {
        llmTask?.cancel()
        llmTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if !llmPaused && isConnected {
                    if let res = try? await bridge.getLlmVerbs(baseURL: bridgeURL, after: llmLastSeq), res.ok {
                        if !res.items.isEmpty {
                            llmVerbs.append(contentsOf: res.items)
                            if llmVerbs.count > 500 {
                                llmVerbs.removeFirst(llmVerbs.count - 500)
                            }
                        }
                        llmLastSeq = max(llmLastSeq, res.lastSeq)
                    }
                }
                try? await Task.sleep(for: .milliseconds(800))
            }
        }
    }

    func stopLlmPolling() {
        llmTask?.cancel()
        llmTask = nil
    }

    func clearLlmVerbs() async {
        llmVerbs.removeAll()
        llmLastSeq = 0
        if isConnected {
            _ = try? await bridge.controlLlmVerbs(baseURL: bridgeURL, enabled: llmPaused ? 0 : 1, clear: 1)
        }
    }

    func toggleLlmPause() async {
        llmPaused.toggle()
        if isConnected {
            _ = try? await bridge.controlLlmVerbs(baseURL: bridgeURL, enabled: llmPaused ? 0 : 1, clear: 0)
        }
    }

    func refreshEntitiesOnce() async {
        guard isConnected else { return }
        if let res = try? await bridge.getNpcEntities(baseURL: bridgeURL, maxDistance: 0), res.ok {
            entities = res.items
        }
    }

    func startEntityPolling() {
        entityTask?.cancel()
        entityTask = Task { [weak self] in
            guard let self else { return }
            await refreshEntitiesOnce()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1000))
                if Task.isCancelled { break }
                if entitiesAutoRefresh && isConnected {
                    await refreshEntitiesOnce()
                }
            }
        }
    }

    func stopEntityPolling() {
        entityTask?.cancel()
        entityTask = nil
    }

    // MARK: NPC Debugger & GOAP Execution

    func refreshNpcTemplates() async {
        guard isConnected else {
            showNotice("请先连接 Unity 桥接", isError: true)
            return
        }
        do {
            let res = try await bridge.getNpcTemplates(baseURL: bridgeURL)
            if res.ok {
                npcTemplates = res.items
            } else {
                showNotice(res.error.isEmpty ? "加载 NPC 模板失败" : res.error, isError: true)
            }
        } catch {
            showNotice("加载 NPC 模板失败：\(error.localizedDescription)", isError: true)
        }
    }

    func resolveAndLoadNpcDetail(tid: Int) async {
        do {
            let list = try await bridge.getNpcList(
                baseURL: bridgeURL,
                filter: "tid:\(tid)",
                typeMask: 17,
                includeUntyped: 0
            )
            // Always skip self player (Bridge prepends player as items[0])
            let nonPlayer = list.items.first { !$0.isPlayer && $0.rid != status?.roleRid && !$0.rid.isEmpty }
            guard let target = nonPlayer else {
                npcDetail = nil
                showNotice("当前场景未刷出 TID \(tid) 的 NPC 实例（可点「拉到身边」或切到当前地图 NPC）", isError: true)
                return
            }
            await loadNpcDetail(rid: target.rid, attrOffset: 0, attrFilter: "")
        } catch {
            showNotice("查询 NPC 实例失败：\(error.localizedDescription)", isError: true)
        }
    }

    func loadNpcDetail(rid: String, attrOffset: Int = 0, attrFilter: String = "") async {
        do {
            let detail = try await bridge.getNpcDetail(
                baseURL: bridgeURL,
                rid: rid,
                attrOffset: attrOffset,
                attrLimit: 50,
                attrFilter: attrFilter
            )
            if detail.ok {
                npcDetail = detail
            } else {
                showNotice(detail.error.isEmpty ? "加载 NPC 详情失败" : detail.error, isError: true)
            }
        } catch {
            showNotice("加载 NPC 详情失败：\(error.localizedDescription)", isError: true)
        }
    }

    func copyAllNpcDetail(rid: String) async {
        do {
            let full = try await bridge.getNpcDetail(baseURL: bridgeURL, rid: rid, attrOffset: 0, attrLimit: 0, attrFilter: "")
            guard full.ok else {
                showNotice(full.error, isError: true)
                return
            }
            var lines: [String] = [
                "Name: \(full.name)",
                "RID: \(full.rid)",
                "TID: \(full.tid)",
                "GlobalId: \(full.globalId)",
                "LocalPos: \(full.localPos)",
                "ServerPos: \(full.serverPos)",
                "",
                "[Infos]",
            ]
            for kv in full.infos {
                lines.append("\(kv.label): \(kv.value)")
            }
            lines.append("")
            lines.append("[Attrs (\(full.attrs.count))]")
            for a in full.attrs {
                lines.append("\(a.attrId)\t\(a.attrName)\t\(a.label)\t\(a.value)\t(\(a.scope))")
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
            showNotice("已复制全部信息与 \(full.attrs.count) 条属性", isError: false)
        } catch {
            showNotice("复制失败：\(error.localizedDescription)", isError: true)
        }
    }

    func executeGoapAction(_ def: QagmGoapActionDef, npcRid: String, npcTid: Int, values: [String: String]) async {
        guard !goapBusy else { return }
        if npcRid == status?.roleRid {
            showNotice("不能对玩家自身执行 NPC GOAP 行为", isError: true)
            return
        }
        goapBusy = true
        defer { goapBusy = false }

        var rid = npcRid
        if settings.goapDragFirst {
            goapStatusText = "正在拉 NPC 到身边..."
            if !rid.isEmpty {
                _ = await sendSingleGm(kind: "server", command: "mon_drag_to_actor \(rid)", silentSuccess: true)
            } else if npcTid > 0 {
                _ = await sendSingleGm(kind: "server", command: "mon_drag_to_actor_by_tid \(npcTid)", silentSuccess: true)
            }
            try? await Task.sleep(for: .milliseconds(1500))
            if rid.isEmpty && npcTid > 0 {
                for _ in 0..<6 {
                    if let list = try? await bridge.getNpcList(baseURL: bridgeURL, filter: "tid:\(npcTid)", typeMask: 17, includeUntyped: 0),
                       let match = list.items.first(where: { !$0.isPlayer && $0.rid != status?.roleRid && !$0.rid.isEmpty }) {
                        rid = match.rid
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }

        guard !rid.isEmpty else {
            goapStatusText = "无法确定 NPC RID"
            showNotice("未能获取到 NPC 实例 RID", isError: true)
            return
        }

        func val(_ k: String, _ fallback: String = "") -> String {
            let v = (values[k] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? fallback : v
        }

        switch def.mode {
        case .directIntentKv:
            switch def.name {
            case "act_use_pill":
                let pill = val("pill", "4030022")
                let give = Int(val("give_num", "1")) ?? 1
                if give > 0 {
                    _ = await sendSingleGm(kind: "server", command: "unit_add_item \(rid) \(pill) \(give)", silentSuccess: true)
                }
                _ = await sendSingleGm(kind: "server", command: "editor_ai_instruct_unit_kv \(rid) \(def.executorTid) medicine=\(pill)")
            case "act_alchemy":
                let formula = val("formula", "4430024")
                let itemNum = val("item_num", "1")
                let mats = val("materials")
                if !mats.isEmpty {
                    for pair in mats.split(separator: ",") {
                        let kv = pair.split(separator: ":")
                        if kv.count == 2 {
                            _ = await sendSingleGm(kind: "server", command: "unit_add_item \(rid) \(kv[0].trimmingCharacters(in: .whitespaces)) \(kv[1].trimmingCharacters(in: .whitespaces))", silentSuccess: true)
                        }
                    }
                }
                if val("learn", "1") == "1" {
                    _ = await sendSingleGm(kind: "server", command: "npc_learn_alchemy_formula \(rid) \(formula)", silentSuccess: true)
                }
                _ = await sendSingleGm(kind: "server", command: "editor_ai_instruct_unit_kv \(rid) \(def.executorTid) formula_tid=\(formula) item_num=\(itemNum)")
            case "act_shop_buy":
                let shop = val("shopID", "14")
                let item = val("item", "4030022")
                let mType = val("money_type", "1")
                let mNum = Int(val("money_num", "10000")) ?? 0
                if mNum > 0 {
                    _ = await sendSingleGm(kind: "server", command: "unit_inc_money \(rid) \(mType) \(mNum)", silentSuccess: true)
                }
                _ = await sendSingleGm(kind: "server", command: "editor_ai_instruct_unit_kv \(rid) \(def.executorTid) shopID=\(shop) item_tid=\(item)")
            case "act_sell_yaodan":
                let yd = val("yaodan", "219102")
                let give = Int(val("give_num", "1")) ?? 1
                if give > 0 {
                    _ = await sendSingleGm(kind: "server", command: "unit_add_item \(rid) \(yd) \(give)", silentSuccess: true)
                }
                _ = await sendSingleGm(kind: "server", command: "editor_ai_instruct_unit_kv \(rid) \(def.executorTid) item_tid=\(yd)")
            default:
                _ = await sendSingleGm(kind: "server", command: "editor_ai_instruct_unit_kv \(rid) \(def.executorTid)")
            }
            goapStatusText = "已下发 \(def.display)"

        case .gatherHerb:
            let mat = val("mat")
            if !mat.isEmpty {
                let slotKey = String(def.name.suffix(4)) // mat0/mat1/mat2
                var cmd = "goap_action \(rid) \(def.name) \(slotKey)=\(mat)"
                let src = val("source")
                if !src.isEmpty { cmd += " source=\(src)" }
                _ = await sendSingleGm(kind: "server", command: cmd)
                goapStatusText = "已下发 \(cmd)"
            } else {
                let herbTid = val("herb_tid", "20072006")
                let beforeRids = Set((try? await bridge.getNpcEntities(baseURL: bridgeURL, maxDistance: 0).items.map(\.rid)) ?? [])
                goapStatusText = "正在创建采集物件 \(herbTid)..."
                _ = await sendSingleGm(kind: "server", command: "create_trigger_entity \(herbTid) 1", silentSuccess: true)

                var spawnedRid = ""
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(300))
                    if let res = try? await bridge.getNpcEntities(baseURL: bridgeURL, maxDistance: 0), res.ok {
                        if let found = res.items.first(where: { !beforeRids.contains($0.rid) && String($0.tid) == herbTid }) {
                            spawnedRid = found.rid
                            break
                        }
                    }
                }
                guard !spawnedRid.isEmpty else {
                    goapStatusText = "等待新采集物件超 6 秒未出现"
                    showNotice("create_trigger_entity \(herbTid) 后未在 /npc/entities 观测到新物件", isError: true)
                    return
                }
                let cmd = "editor_ai_instruct_unit_kv \(rid) \(def.executorTid) gather_rid=\(spawnedRid) gather_tid=\(herbTid)"
                _ = await sendSingleGm(kind: "server", command: cmd)
                goapStatusText = "已就位物件 \(spawnedRid) 并下发采集"
            }

        case .goapAction:
            _ = await sendSingleGm(kind: "server", command: "goap_action \(rid) \(def.name)")
            goapStatusText = "已下发 goap_action \(def.name)"

        case .customGoap:
            let act = val("action_name")
            guard !act.isEmpty else {
                showNotice("请填写 Action 名称", isError: true)
                return
            }
            let extra = val("kv_args")
            let cmd = extra.isEmpty ? "goap_action \(rid) \(act)" : "goap_action \(rid) \(act) \(extra)"
            _ = await sendSingleGm(kind: "server", command: cmd)
            goapStatusText = "已下发 \(act)"
        }
    }

    // MARK: Mission Debug Polling (600ms while Mission tab active)

    func startMissionPolling() {
        missionTask?.cancel()
        missionTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if !missionPaused && isConnected {
                    await pollMissionTick()
                }
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }

    func stopMissionPolling() {
        missionTask?.cancel()
        missionTask = nil
    }

    func pollMissionTick() async {
        guard isConnected else { return }
        if let list = try? await bridge.getMissionList(baseURL: bridgeURL, sig: missionListSig), list.ok {
            if !list.same {
                missionList = list
                missionListSig = list.sig
                if missionSelectedKey.isEmpty, let first = list.items.first {
                    missionSelectedKey = first.id
                }
            }
        }

        if let sel = missionList?.items.first(where: { $0.id == missionSelectedKey }) {
            if let det = try? await bridge.getMissionDetail(baseURL: bridgeURL, gid: sel.gid, rid: sel.rid), det.ok {
                missionDetail = det
            }
        }

        if let ev = try? await bridge.getMissionEvents(baseURL: bridgeURL, after: missionEventAfter), ev.ok {
            if ev.boot != missionEventBoot {
                missionEventBoot = ev.boot
                missionEvents.removeAll()
                missionEventAfter = 0
            }
            if !ev.items.isEmpty {
                missionEvents.append(contentsOf: ev.items)
                if missionEvents.count > 500 {
                    missionEvents.removeFirst(missionEvents.count - 500)
                }
            }
            missionEventAfter = max(missionEventAfter, ev.last)
        }

        if let rc = try? await bridge.getMissionRc(baseURL: bridgeURL, after: missionRcAfter), rc.ok {
            if rc.boot != missionRcBoot {
                missionRcBoot = rc.boot
                missionRcAfter = 0
            }
            var merged = rc
            if !rc.logs.isEmpty {
                let prev = missionRc.logs
                merged.logs = Array((prev + rc.logs).suffix(500))
            } else {
                merged.logs = missionRc.logs
            }
            missionRc = merged
            missionRcAfter = max(missionRcAfter, rc.last)
        }

        if let cs = try? await bridge.getMissionCs(baseURL: bridgeURL), cs.ok {
            missionCs = cs
        }
    }

    func startRealComplete(rid: String, step: Int, mode: String, index: Int? = nil) async {
        do {
            let res = try await bridge.startMissionRc(baseURL: bridgeURL, rid: rid, step: step, mode: mode, index: index)
            if res.ok {
                showNotice(res.msg.isEmpty ? "已启动真完成（\(mode)）" : res.msg, isError: false)
                await pollMissionTick()
            } else {
                showNotice(res.effectiveError, isError: true)
            }
        } catch {
            showNotice("启动真完成失败：\(error.localizedDescription)", isError: true)
        }
    }

    func stopRealComplete() async {
        _ = try? await bridge.stopMissionRc(baseURL: bridgeURL)
        await pollMissionTick()
    }

    func clearRealComplete() async {
        _ = try? await bridge.clearMissionRc(baseURL: bridgeURL)
        missionRc.logs.removeAll()
        await pollMissionTick()
    }

    func skipCutscene() async {
        do {
            let res = try await bridge.skipMissionCs(baseURL: bridgeURL)
            showNotice(res.ok ? (res.msg.isEmpty ? "已触发 Cutscene.Skip()" : res.msg) : res.effectiveError, isError: !res.ok)
            await pollMissionTick()
        } catch {
            showNotice("跳过过场失败：\(error.localizedDescription)", isError: true)
        }
    }
}
