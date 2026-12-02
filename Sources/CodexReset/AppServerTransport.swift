import Foundation

/// JSON-RPC 传输抽象。当前只使用本 App 自己启动的 stdio app-server；
/// 不连接桌面 app 的私有 stdio，也不暴露本地 TCP 端口。
protocol AppServerTransport: AnyObject {
    var onText: ((String) -> Void)? { get set }
    var onClose: ((Swift.Error?) -> Void)? { get set }
    var isOpen: Bool { get }
    var diagnosticTail: String { get }
    /// 本传输拥有的子进程 PID（仅 stdio 自有 server 有值）。
    var ownedProcessIdentifier: Int32? { get }

    func start() throws
    func send(_ text: String) throws
    func close()
}

extension AppServerTransport {
    var ownedProcessIdentifier: Int32? { nil }
}

/// `codex app-server` 的标准输入/输出传输（换行分隔 JSON-RPC）。
/// 本类独占自己启动的子进程；只会终止这个子进程，绝不按命令行模式扫描其他进程。
///
/// 管道读取使用 POSIX read(2)：macOS 26 上 FileHandle 的阻塞管道读存在不唤醒的
/// 回归，不能用 read(upToCount:) 作为读循环。
final class StdioTransport: AppServerTransport {
    enum TransportError: Swift.Error, CustomStringConvertible {
        case spawnFailed(String)
        case closed
        case writeFailed(String)

        var description: String {
            switch self {
            case .spawnFailed(let message): return "app-server 启动失败: \(message)"
            case .closed: return "app-server 连接已关闭"
            case .writeFailed(let message): return "写入 app-server 失败: \(message)"
            }
        }
    }

    private let binaryPath: String
    private let codexHome: String

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var open = false
    private var closeNotified = false
    private var stderrTail = ""

    var onText: ((String) -> Void)?
    var onClose: ((Swift.Error?) -> Void)?

    var diagnosticTail: String {
        stateLock.lock(); defer { stateLock.unlock() }
        return stderrTail
    }

    var isOpen: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard open else { return false }
        return process?.isRunning ?? false
    }

    var ownedProcessIdentifier: Int32? {
        stateLock.lock(); defer { stateLock.unlock() }
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    init(binaryPath: String, codexHome: String) {
        self.binaryPath = binaryPath
        self.codexHome = codexHome
    }

    /// 本 App 独占 app-server 的进程参数（只影响该子进程，不写 config.toml）。
    /// - `cli_auth_credentials_store=file`：launchd 下访问登录 Keychain 可能失败；
    ///   仅在 `auth.json` 存在时使用。
    /// - `thread_unload_delay_secs=0`：`thread/unsubscribe` 后尽快卸载线程并释放
    ///   `thread-writer-locks`。默认 60 秒会让桌面端在恢复后一分钟内仍看到
    ///   「对话已在另一个应用中打开」。
    static func appServerArguments(codexHome: String) -> [String] {
        var arguments: [String] = []
        if FileManager.default.fileExists(atPath: codexHome + "/auth.json") {
            arguments += ["-c", "cli_auth_credentials_store=\"file\""]
        }
        arguments += ["-c", "thread_unload_delay_secs=0", "app-server"]
        return arguments
    }

    func start() throws {
        guard FileManager.default.isExecutableFile(atPath: binaryPath) else {
            throw TransportError.spawnFailed("可执行文件不存在: \(binaryPath)")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = Self.appServerArguments(codexHome: codexHome)

        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = codexHome
        // 不把启动终端的活动线程/会话注入到本 App 的独立 app-server。
        env.removeValue(forKey: "CODEX_THREAD_ID")
        env.removeValue(forKey: "CODEX_SESSION_ID")
        let binaryDir = URL(fileURLWithPath: binaryPath).deletingLastPathComponent().path
        env["PATH"] = [
            binaryDir, "/opt/homebrew/bin", "/usr/local/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ].joined(separator: ":")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.terminationHandler = { [weak self] _ in
            self?.finishClose(error: nil)
        }

        do {
            try proc.run()
        } catch {
            throw TransportError.spawnFailed("\(error)")
        }

        process = proc
        stdinHandle = inPipe.fileHandleForWriting
        stdoutHandle = outPipe.fileHandleForReading
        stderrHandle = errPipe.fileHandleForReading

        stateLock.lock()
        open = true
        closeNotified = false
        stateLock.unlock()

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            guard let self, let text = String(data: data, encoding: .utf8) else { return }
            self.stateLock.lock()
            self.stderrTail = String((self.stderrTail + text).suffix(4000))
            self.stateLock.unlock()
        }

        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "codex-stdio-read"
        thread.stackSize = 512 * 1024
        thread.start()
    }

    func send(_ text: String) throws {
        guard isOpen, let handle = stdinHandle else { throw TransportError.closed }
        guard let payload = (text + "\n").data(using: .utf8) else {
            throw TransportError.writeFailed("UTF-8 编码失败")
        }
        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            try handle.write(contentsOf: payload)
        } catch {
            throw TransportError.writeFailed("\(error)")
        }
    }

    func close() {
        stateLock.lock()
        let alreadyNotified = closeNotified
        closeNotified = true
        open = false
        stateLock.unlock()
        guard !alreadyNotified else { return }
        terminateOwnedProcess()
        cleanupHandles()
        onClose?(nil)
    }

    // MARK: - 内部

    private func readLoop() {
        guard let handle = stdoutHandle else { return }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            var n: Int
            repeat {
                n = chunk.withUnsafeMutableBytes { read(handle.fileDescriptor, $0.baseAddress, $0.count) }
            } while n < 0 && errno == EINTR
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[0..<n])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                let line = String(decoding: lineData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty { onText?(line) }
            }
        }
        finishClose(error: nil)
    }

    /// 统一收尾：只通知一次，并保证子进程不残留。
    private func finishClose(error: Swift.Error?) {
        stateLock.lock()
        let alreadyNotified = closeNotified
        closeNotified = true
        open = false
        stateLock.unlock()
        guard !alreadyNotified else { return }
        terminateOwnedProcess()
        cleanupHandles()
        onClose?(error)
    }

    /// 只终止本对象启动的进程：先关 stdin（server 读到 EOF 会自行退出）→ SIGTERM → SIGKILL。
    private func terminateOwnedProcess() {
        guard let proc = process, proc.isRunning else { return }

        writeLock.lock()
        try? stdinHandle?.close()
        writeLock.unlock()

        let gracefulDeadline = Date().addingTimeInterval(0.5)
        while proc.isRunning && Date() < gracefulDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            let terminateDeadline = Date().addingTimeInterval(2.0)
            while proc.isRunning && Date() < terminateDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
    }

    private func cleanupHandles() {
        stderrHandle?.readabilityHandler = nil
        stdoutHandle?.readabilityHandler = nil
        stderrHandle = nil
        stdoutHandle = nil
        stdinHandle = nil
        stateLock.lock()
        process = nil
        stateLock.unlock()
    }
}
