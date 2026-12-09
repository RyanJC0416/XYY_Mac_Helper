import SwiftUI
import AppKit
import Foundation

/// 实时读取 macOS 客户端 `Player.log` 的 Console 面板（替代客户端内报错自动弹窗）。
struct MacPlayerConsoleCard: View {
    enum Level: String, CaseIterable, Identifiable {
        case all = "全部"
        case error = "Error"
        case warn = "Warn"
        case info = "Log"
        var id: String { rawValue }
    }

    struct LogEntry: Identifiable, Equatable {
        let id: Int
        let level: Level
        let header: String
        let detail: String
    }

    @State private var logPath: String = ""
    @State private var entries: [LogEntry] = []
    @State private var filterLevel: Level = .all
    @State private var searchText: String = ""
    @State private var isLive: Bool = true
    @State private var autoScroll: Bool = true
    @State private var isExpanded: Bool = true
    @State private var baselineOffset: UInt64 = 0
    @State private var lastFileSize: UInt64 = 0
    @State private var lastMtime: Date? = nil
    @State private var copiedFeedback: Bool = false

    private static let maxTailBytes: UInt64 = 256 * 1024
    private static let maxEntries: Int = 400

    private var errorCount: Int { entries.filter { $0.level == .error }.count }
    private var warnCount: Int { entries.filter { $0.level == .warn }.count }

    private var filteredEntries: [LogEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { e in
            if filterLevel != .all && e.level != filterLevel { return false }
            if !q.isEmpty {
                return e.header.lowercased().contains(q) || e.detail.lowercased().contains(q)
            }
            return true
        }
    }

    var body: some View {
        Card(
            title: "客户端 Console 日志 (Player.log)",
            icon: "terminal.fill",
            subtitle: logPath.isEmpty ? "未检测到 Player.log（启动游戏后自动捕获）" : shortPath(logPath)
        ) {
            HStack(spacing: 6) {
                if errorCount > 0 {
                    Pill(text: "\(errorCount) Error", color: .red)
                }
                if warnCount > 0 {
                    Pill(text: "\(warnCount) Warn", color: .orange)
                }
                Button {
                    isLive.toggle()
                    if isLive { reloadNow() }
                } label: {
                    Label(isLive ? "实时跟踪" : "已暂停", systemImage: isLive ? "dot.radiowaves.left.and.right" : "pause.circle")
                        .font(.system(size: 11))
                }
                .controlSize(.small)

                Button {
                    isExpanded.toggle()
                } label: {
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11))
                }
                .controlSize(.small)
                .help(isExpanded ? "收起 Console" : "展开 Console")
            }
        } content: {
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    // 工具栏：级别筛选 + 关键字搜索 + 操作按钮
                    HStack(spacing: 8) {
                        Picker("", selection: $filterLevel) {
                            ForEach(Level.allCases) { lv in
                                Text(lv.rawValue).tag(lv)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 210)
                        .controlSize(.small)

                        TextField("过滤关键字…", text: $searchText)
                            .font(Theme.monoSmall)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 220)

                        Toggle("自动滚底", isOn: $autoScroll)
                            .font(.system(size: 11))
                            .toggleStyle(.checkbox)

                        Spacer()

                        Button("清屏") {
                            clearDisplay()
                        }
                        .controlSize(.small)

                        Button(copiedFeedback ? "已复制" : "复制") {
                            let text = filteredEntries
                                .map { $0.detail.isEmpty ? $0.header : "\($0.header)\n\($0.detail)" }
                                .joined(separator: "\n")
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            copiedFeedback = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copiedFeedback = false
                            }
                        }
                        .controlSize(.small)
                        .disabled(filteredEntries.isEmpty)

                        Button("访达") {
                            if !logPath.isEmpty {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: logPath)])
                            }
                        }
                        .controlSize(.small)
                        .disabled(logPath.isEmpty)
                    }

                    // 日志内容区
                    if filteredEntries.isEmpty {
                        Text(logPath.isEmpty ? "尚未找到客户端 Player.log，启动 Mac 原生客户端后会自动显示。" : "当前筛选条件下暂无日志输出。")
                            .font(Theme.monoSmall)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 96, alignment: .center)
                            .background(Theme.wellBackground)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                    } else {
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    ForEach(filteredEntries) { entry in
                                        HStack(alignment: .top, spacing: 6) {
                                            Text(badgeText(entry.level))
                                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                                .foregroundStyle(badgeColor(entry.level))
                                                .frame(width: 34, alignment: .leading)
                                                .padding(.top, 1)

                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(entry.header)
                                                    .font(Theme.monoSmall)
                                                    .foregroundStyle(entry.level == .error ? Color.red : (entry.level == .warn ? Color.orange : Color.primary))
                                                    .textSelection(.enabled)
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                if !entry.detail.isEmpty {
                                                    Text(entry.detail)
                                                        .font(.system(size: 10, design: .monospaced))
                                                        .foregroundStyle(.secondary)
                                                        .textSelection(.enabled)
                                                        .lineLimit(4)
                                                        .frame(maxWidth: .infinity, alignment: .leading)
                                                }
                                            }
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(entry.level == .error ? Color.red.opacity(0.06) : Color.clear)
                                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                        .id(entry.id)
                                    }
                                }
                                .padding(6)
                            }
                            .frame(height: 250)
                            .background(Theme.wellBackground)
                            .clipShape(RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: Theme.Metric.innerRadius, style: .continuous)
                                    .strokeBorder(Theme.border, lineWidth: 1)
                            )
                            .onChange(of: filteredEntries.last?.id) { _, lastId in
                                if autoScroll, let lastId {
                                    proxy.scrollTo(lastId, anchor: .bottom)
                                }
                            }
                        }
                    }
                }
            }
        }
        .task {
            reloadNow()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if isLive && isExpanded {
                    reloadNow()
                }
            }
        }
    }

    private func badgeText(_ lv: Level) -> String {
        switch lv {
        case .error: return "ERR"
        case .warn: return "WARN"
        case .info, .all: return "LOG"
        }
    }

    private func badgeColor(_ lv: Level) -> Color {
        switch lv {
        case .error: return .red
        case .warn: return .orange
        case .info, .all: return .secondary
        }
    }

    private func shortPath(_ p: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return p.hasPrefix(home) ? "~" + p.dropFirst(home.count) : p
    }

    private func clearDisplay() {
        baselineOffset = lastFileSize
        entries = []
    }

    private func reloadNow() {
        let resolved = Self.findPlayerLogPath()
        if resolved != logPath {
            logPath = resolved
            baselineOffset = 0
            lastFileSize = 0
            lastMtime = nil
        }
        guard !resolved.isEmpty else {
            entries = []
            return
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved) else { return }
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = attrs[.modificationDate] as? Date
        if fileSize < baselineOffset {
            // 客户端重启覆写了 Player.log，自动重置清屏基线
            baselineOffset = 0
        }
        if fileSize == lastFileSize && mtime == lastMtime && !entries.isEmpty {
            return
        }
        lastFileSize = fileSize
        lastMtime = mtime

        let startOffset = max(baselineOffset, fileSize > Self.maxTailBytes ? fileSize - Self.maxTailBytes : 0)
        guard let fh = FileHandle(forReadingAtPath: resolved) else { return }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: startOffset)
            let data = try fh.readToEnd() ?? Data()
            var text = String(decoding: data, as: UTF8.self)
            if startOffset > baselineOffset, let nl = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: nl)...])
            }
            entries = Self.parseEntries(text)
        } catch {
            return
        }
    }

    private static func findPlayerLogPath() -> String {
        let logsRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs")
        let preferred = [
            logsRoot.appendingPathComponent("DefaultCompany/代号：逍遥游/Player.log").path,
            logsRoot.appendingPathComponent("tencent/代号：逍遥游/Player.log").path,
            logsRoot.appendingPathComponent("DefaultCompany/Summer/Player.log").path,
        ]
        var candidates: [(path: String, mtime: Date)] = []
        for p in preferred {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: p),
               let m = attrs[.modificationDate] as? Date {
                candidates.append((p, m))
            }
        }
        if let best = candidates.max(by: { $0.mtime < $1.mtime }) {
            return best.path
        }
        return ""
    }

    private static func parseEntries(_ text: String) -> [LogEntry] {
        let rawLines = text.components(separatedBy: .newlines)
        var result: [LogEntry] = []
        var curHeader: String? = nil
        var curDetail: [String] = []
        var nextId = 1

        func flush() {
            guard let h = curHeader else { return }
            let d = curDetail.joined(separator: "\n")
            let lv = classify(header: h, detail: d)
            result.append(LogEntry(id: nextId, level: lv, header: h, detail: d))
            nextId += 1
            curHeader = nil
            curDetail.removeAll(keepingCapacity: true)
        }

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                flush()
                continue
            }
            if curHeader == nil {
                curHeader = trimmed
            } else if isStackLine(trimmed) {
                curDetail.append(trimmed)
            } else {
                flush()
                curHeader = trimmed
            }
        }
        flush()

        if result.count > maxEntries {
            return Array(result.suffix(maxEntries))
        }
        return result
    }

    private static func isStackLine(_ line: String) -> Bool {
        if line.hasPrefix("at ") || line.hasPrefix("UnityEngine.") || line.hasPrefix("Summer.")
            || line.hasPrefix("Performance.") || line.hasPrefix("System.") || line.hasPrefix("EcoEngine.") {
            return line.contains("(") || line.contains(":")
        }
        return false
    }

    private static func classify(header: String, detail: String) -> Level {
        let lower = header.lowercased()
        if lower.contains("exception") || lower.contains("[error]") || lower.contains("error:")
            || lower.contains("sigbus") || lower.contains("sigsegv") || lower.contains("assertion")
            || lower.contains("not found") || lower.contains("crash") || lower.contains("失败") {
            return .error
        }
        if lower.contains("warn") || lower.contains("[w]") || lower.contains("告警") || lower.contains("警告") {
            return .warn
        }
        return .info
    }
}
