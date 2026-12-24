import Foundation
import Darwin

/// 外部 Agent / 终端 CLI 写入的共享 JSONL 事件（~/Library/Caches/XYY_Mac_Helper/agent_cli_events.jsonl）
struct AgentCliEvent: Decodable, Sendable {
    let ts: String?
    let epoch: Double?
    let pid: Int?
    let module: String
    let action: String
    let event: String
    let level: String?
    let message: String?
    let server: String?
    let success: Bool?
    let service_state: String?
    let version_summary: String?
}

/// 轻量常驻文件尾追监听器：仅读取 App 启动后追加的新增量事件（启动时不回放旧历史），
/// 使用 DispatchSourceFileSystemObject + 1.5s 兜底定时器，自动处理文件新建、截断与重建。
final class AgentEventWatcher: @unchecked Sendable {
    static let eventFilePath: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Caches/XYY_Mac_Helper/agent_cli_events.jsonl"
    }()

    private let queue = DispatchQueue(label: "local.tools.xyy-mac-helper.agent-event-watcher", qos: .utility)
    private var fileSource: DispatchSourceFileSystemObject?
    private var timerSource: DispatchSourceTimer?
    private var fd: Int32 = -1
    private var currentInode: UInt64 = 0
    private var offset: UInt64 = 0
    private var partialBuffer = Data()
    private var started = false
    private var handler: (@Sendable (AgentCliEvent) -> Void)?

    func start(onEvent: @escaping @Sendable (AgentCliEvent) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.handler = onEvent

            // 启动时刻直接定位到当前 EOF，避免刷一屏旧历史
            if let st = Self.statPath(Self.eventFilePath) {
                self.offset = UInt64(max(0, st.st_size))
                self.currentInode = st.st_ino
                self.attachFileWatch()
            } else {
                self.offset = 0
                self.currentInode = 0
            }

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(400))
            timer.setEventHandler { [weak self] in
                self?.pollTick()
            }
            self.timerSource = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.started = false
            self.timerSource?.cancel()
            self.timerSource = nil
            self.detachFileWatch()
            self.handler = nil
        }
    }

    deinit {
        timerSource?.cancel()
        fileSource?.cancel()
        if fd >= 0 { close(fd) }
    }

    private static func statPath(_ path: String) -> stat? {
        var st = stat()
        if stat(path, &st) == 0 {
            return st
        }
        return nil
    }

    private func detachFileWatch() {
        if let src = fileSource {
            src.cancel()
            fileSource = nil
        }
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    private func attachFileWatch() {
        detachFileWatch()
        let newFd = open(Self.eventFilePath, O_EVTONLY)
        guard newFd >= 0 else { return }
        fd = newFd
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: newFd,
            eventMask: [.write, .extend, .delete, .rename, .attrib],
            queue: queue
        )
        src.setEventHandler { [weak self] in
            self?.pollTick()
        }
        src.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.fd == newFd {
                close(newFd)
                self.fd = -1
            }
        }
        fileSource = src
        src.resume()
    }

    private func pollTick() {
        guard started else { return }
        guard let st = Self.statPath(Self.eventFilePath) else {
            if fd >= 0 {
                detachFileWatch()
                currentInode = 0
                offset = 0
                partialBuffer.removeAll(keepingCapacity: false)
            }
            return
        }

        let fileSize = UInt64(max(0, st.st_size))
        let inodeChanged = (currentInode != 0 && st.st_ino != currentInode)

        if fd < 0 || inodeChanged {
            let wasUnattached = (currentInode == 0)
            currentInode = st.st_ino
            if inodeChanged {
                // 文件被截断重命名（trim），跳过旧内容仅追踪新写入
                offset = fileSize
                partialBuffer.removeAll(keepingCapacity: false)
            } else if wasUnattached {
                // App 启动时文件尚不存在，如今首次出现 -> 从头读取这批刚产生的事件
                offset = 0
                partialBuffer.removeAll(keepingCapacity: false)
            }
            attachFileWatch()
        }

        if fileSize < offset {
            // 原地 truncate -> 从 0 重新读取
            offset = 0
            partialBuffer.removeAll(keepingCapacity: false)
        }

        guard fileSize > offset else { return }
        readNewChunk(upTo: fileSize)
    }

    private func readNewChunk(upTo fileSize: UInt64) {
        let readFd = open(Self.eventFilePath, O_RDONLY)
        guard readFd >= 0 else { return }
        defer { close(readFd) }

        guard lseek(readFd, off_t(offset), SEEK_SET) >= 0 else { return }
        let toRead = Int(min(fileSize - offset, 512 * 1024))
        guard toRead > 0 else { return }

        var buf = [UInt8](repeating: 0, count: toRead)
        let n = read(readFd, &buf, toRead)
        guard n > 0 else { return }
        offset += UInt64(n)
        partialBuffer.append(contentsOf: buf[0..<n])

        let decoder = JSONDecoder()
        while let nl = partialBuffer.firstIndex(of: 0x0A) {
            let lineData = partialBuffer.subdata(in: 0..<nl)
            partialBuffer.removeSubrange(0...nl)
            if lineData.isEmpty { continue }
            if let ev = try? decoder.decode(AgentCliEvent.self, from: lineData) {
                handler?(ev)
            }
        }
    }
}
