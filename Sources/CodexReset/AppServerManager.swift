import Foundation

/// 管理本机 Codex app-server 连接：
/// - 运行时发现桌面 app 与 CLI；
/// - 用官方 stdio 传输启动一个由本 App 独占的子进程；
/// - 只终止这个子进程，绝不按命令行模式杀其他 Codex/Agent 进程。
final class AppServerManager {
    enum Mode: String {
        case ownServer = "own-server"
        case none = "none"
    }

    let codexHome: String
    private(set) var mode: Mode = .none
    private(set) var resolvedBinaryPath: String?
    private(set) var resolvedBinaryVersion: String?
    private(set) var desktopApp: CodexRuntime.DesktopApp?
    private var ownTransport: StdioTransport?

    init(codexHome: String) {
        self.codexHome = codexHome
    }

    /// 启动独立的官方 app-server（stdio）。返回的 client 由调用方初始化。
    func startOwnServer() throws -> AppServerClient {
        stopOwnServer()

        let app = CodexRuntime.discoverDesktopApp()
        desktopApp = app
        let resolution = CodexRuntime.discoverCLI(desktopApp: app)
        let runtime: CodexRuntime.Runtime
        switch resolution {
        case .success(let value):
            runtime = value
        case .failure(let error):
            throw error
        }
        resolvedBinaryPath = runtime.path
        resolvedBinaryVersion = runtime.version

        let transport = StdioTransport(binaryPath: runtime.path, codexHome: codexHome)
        let client = AppServerClient(transport: transport)
        do {
            try client.connect()
            ownTransport = transport
            mode = .ownServer
            return client
        } catch {
            transport.close()
            mode = .none
            throw error
        }
    }

    /// 只关闭本类持有的 stdio 子进程；没有按进程名扫描的逻辑。
    func stopOwnServer() {
        ownTransport?.close()
        ownTransport = nil
        if mode == .ownServer { mode = .none }
    }

    deinit {
        stopOwnServer()
    }
}
