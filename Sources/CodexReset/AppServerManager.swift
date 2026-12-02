import Foundation

/// 管理 app-server 连接：
/// 1. 如果旧版 Codex 提供了 remote-control Unix socket，优先复用它
/// 2. 否则自起一个独立 app-server 实例（共享同一 CODEX_HOME 的 auth 与 sqlite）
///
/// 安全约束：只终止本类通过 Process 启动的子进程，绝不按命令行模式杀进程。
final class AppServerManager {
    enum Mode: String {
        case desktopControl = "desktop-control"
        case ownServer = "own-server"
        case none = "none"
    }

    let codexHome: String
    private var ownProcess: Process?
    private var ownErrorPipe: Pipe?
    private(set) var mode: Mode = .none
    /// 最近一次解析到的 Codex CLI 路径（用于日志与排障）
    private(set) var resolvedBinaryPath: String?
    /// 最近一次 spawn 的错误输出（stderr）
    private var lastSpawnError: String?

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    /// 旧版 Codex 的 remote-control 控制 socket 路径
    var controlSocketPath: String {
        codexHome + "/app-server-control/app-server-control.sock"
    }

    func controlSocketExists() -> Bool {
        FileManager.default.fileExists(atPath: controlSocketPath)
    }

    /// 尝试连接旧版桌面 app 的控制 socket（Path A）。
    /// 新版 Codex 已移除该功能，因此这里失败是正常情况。
    func connectToDesktopControl() throws -> AppServerClient? {
        guard controlSocketExists() else { return nil }
        let ws = WebSocketClient(transport: .unix(path: controlSocketPath))
        let client = AppServerClient(ws: ws)
        do {
            try client.connect()
            mode = .desktopControl
            return client
        } catch {
            client.close()
            mode = .none
            return nil
        }
    }

    /// 自起一个独立 app-server 实例（当前 Codex 的主要通道）。
    func startOwnServer() throws -> AppServerClient {
        // Never reuse a stale child from a previous failed attempt.
        stopOwnServer()

        let resolution: CodexCLIResolver.Resolution
        switch CodexCLIResolver.resolve() {
        case .success(let value):
            resolution = value
        case .failure(let error):
            throw error
        }
        resolvedBinaryPath = resolution.path

        let port = try Self.freePort()
        lastSpawnError = nil

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: resolution.path)
        proc.arguments = ["app-server", "--listen", "ws://127.0.0.1:\(port)"]
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = codexHome
        // launchd 等最小环境下 PATH 不含用户安装目录。把 CLI 所在目录放在
        // 最前面，既能让 shell 包装器找到 node，也不改变 Codex 自身的 PATH 语义。
        let binaryDir = URL(fileURLWithPath: resolution.path).deletingLastPathComponent().path
        let pathDirs = [binaryDir, "/opt/homebrew/bin", "/usr/local/bin",
                        "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        env["PATH"] = pathDirs.joined(separator: ":")
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice

        // 捕获 stderr 便于排查（EOF 时必须移除 handler，避免空转）
        let errPipe = Pipe()
        proc.standardError = errPipe
        ownErrorPipe = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let s = String(data: data, encoding: .utf8) {
                self?.lastSpawnError = (self?.lastSpawnError ?? "") + s
            }
        }

        do {
            try proc.run()
        } catch {
            stopOwnServer()
            throw WebSocketClient.Error.connectionFailed(
                "无法启动 Codex CLI（\(resolution.path)）: \(error)"
            )
        }
        ownProcess = proc

        // 等待 app-server 接受 TCP 连接（最多 15 秒）
        let deadline = Date().addingTimeInterval(15)
        var ready = false
        while Date() < deadline {
            if Self.pingReady(port: port) { ready = true; break }
            Thread.sleep(forTimeInterval: 0.2)
        }
        if !ready {
            let detail = lastSpawnError ?? "无输出"
            stopOwnServer()
            throw WebSocketClient.Error.connectionFailed(
                "独立 app-server 启动超时（\(resolution.path)）: \(detail)"
            )
        }

        let ws = WebSocketClient(transport: .tcp(host: "127.0.0.1", port: port))
        let client = AppServerClient(ws: ws)
        do {
            try client.connect()
            mode = .ownServer
            return client
        } catch {
            stopOwnServer()
            throw error
        }
    }

    /// 只终止本类持有的子进程；绝不匹配其他 Codex/Agent 进程。
    func stopOwnServer() {
        ownErrorPipe?.fileHandleForReading.readabilityHandler = nil
        try? ownErrorPipe?.fileHandleForReading.close()
        ownErrorPipe = nil

        if let proc = ownProcess {
            if proc.isRunning {
                proc.terminate()
                let deadline = Date().addingTimeInterval(2)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.1)
                }
                if proc.isRunning {
                    // Still our own child; force it down so it cannot keep a
                    // thread writer lock after CodexReset exits.
                    kill(proc.processIdentifier, SIGKILL)
                }
            }
            ownProcess = nil
        }
        if mode == .ownServer { mode = .none }
    }

    deinit {
        stopOwnServer()
    }

    // MARK: - 辅助

    /// 探测端口是否已可连接（等价于 readyz 200；用裸 TCP 避免主线程 URLSession 死锁）
    private static func pingReady(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = CFSwapInt16HostToBig(port)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    /// 获取一个空闲端口
    private static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw WebSocketClient.Error.connectionFailed("bind 失败")
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        var out = sockaddr_in()
        withUnsafeMutablePointer(to: &out) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                _ = getsockname(fd, sa, &len)
            }
        }
        return CFSwapInt16BigToHost(out.sin_port)
    }
}
