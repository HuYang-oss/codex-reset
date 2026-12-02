import Foundation
import Darwin

/// 只读判断 `thread-writer-locks/<threadId>.lock` 当前由哪个进程持有。
///
/// Codex 使用 flock（见 codex-rs/rollout/src/writer_lock.rs）。锁文件在进程退出后
/// 可能仍留在磁盘上，因此「文件存在」不能证明有人持锁；本类用 `lsof` 查询打开
/// 该文件的 PID，再用 `proc_pidpath` 区分桌面端、其他 Agent 与本 App。
///
/// 不做 flock 探测、不删除/改名锁文件、不结束任何进程。
final class LockInspector {
    struct Result: Equatable {
        let owner: WriterOwner
        let pid: Int32?
        let detail: String
    }

    private let codexHome: String
    private let lsofPath: String
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var cache: [String: (at: Date, result: Result)] = [:]
    private let cacheTTL: TimeInterval

    init(codexHome: String,
         lsofPath: String = "/usr/sbin/lsof",
         timeout: TimeInterval = 2.5,
         cacheTTL: TimeInterval = 3) {
        self.codexHome = codexHome
        self.lsofPath = lsofPath
        self.timeout = timeout
        self.cacheTTL = cacheTTL
    }

    func inspect(threadId: String,
                 ownServerPID: Int32?,
                 desktopBundlePath: String?) -> Result {
        guard ThreadID.isValid(threadId) else {
            return Result(owner: .unknown, pid: nil, detail: "无效的线程 ID")
        }
        let path = codexHome + "/thread-writer-locks/" + threadId + ".lock"
        guard FileManager.default.fileExists(atPath: path) else {
            return Result(owner: .none, pid: nil, detail: "没有锁文件")
        }
        lock.lock()
        if let cached = cache[threadId], Date().timeIntervalSince(cached.at) < cacheTTL {
            lock.unlock()
            return cached.result
        }
        lock.unlock()

        let result = inspectUncached(path: path,
                                     ownServerPID: ownServerPID,
                                     desktopBundlePath: desktopBundlePath)
        lock.lock()
        cache[threadId] = (Date(), result)
        if cache.count > 256 { cache.removeAll(keepingCapacity: true) }
        lock.unlock()
        return result
    }

    func invalidate(threadId: String? = nil) {
        lock.lock()
        if let threadId { cache.removeValue(forKey: threadId) } else { cache.removeAll() }
        lock.unlock()
    }

    private func inspectUncached(path: String,
                                 ownServerPID: Int32?,
                                 desktopBundlePath: String?) -> Result {
        guard FileManager.default.isExecutableFile(atPath: lsofPath) else {
            return Result(owner: .unknown, pid: nil, detail: "lsof 不可用")
        }
        let pids = lsofPIDs(path: path)
        guard let pids else {
            return Result(owner: .unknown, pid: nil, detail: "无法查询锁文件持有者")
        }
        let live = pids.filter { $0 > 0 }
        if live.isEmpty {
            return Result(owner: .none, pid: nil, detail: "没有进程打开锁文件")
        }
        if let own = ownServerPID, live.contains(own) {
            return Result(owner: .ours, pid: own, detail: "自有 app-server 持有")
        }
        let desktopPath = desktopBundlePath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        for pid in live {
            if let executable = Self.processPath(pid: pid) {
                let normalized = URL(fileURLWithPath: executable).standardizedFileURL.path
                if let desktopPath, normalized.hasPrefix(desktopPath + "/") {
                    return Result(owner: .desktop, pid: pid, detail: "桌面端 app-server 持有")
                }
            }
        }
        return Result(owner: .otherAgent, pid: live.first,
                      detail: "其他 Codex 进程持有（PID \(live.map(String.init).joined(separator: ", "))）")
    }

    /// `lsof -nP -t -- <path>`：只输出 PID，不解析端口/主机名。
    private func lsofPIDs(path: String) -> [Int32]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: lsofPath)
        proc.arguments = ["-nP", "-t", "--", path]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        do {
            try proc.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            proc.terminate()
            let killDeadline = Date().addingTimeInterval(0.5)
            while proc.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
            return nil
        }
        guard proc.terminationStatus == 0 || proc.terminationStatus == 1 else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        let pids = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
        return pids
    }

    static func processPath(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
