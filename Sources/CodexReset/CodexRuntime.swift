import Foundation
import AppKit

/// 本机 Codex 运行时发现：桌面 app bundle、独立 CLI、实际可执行文件、
/// Bundle ID、进程名、URL scheme 与版本。
///
/// 不依赖启动终端的环境变量；launchd 的 PATH 很小时也能找到官方安装。
enum CodexRuntime {
    struct DesktopApp: Equatable {
        let bundleURL: URL
        let bundleIdentifier: String
        let displayName: String
        let processName: String
        let urlScheme: String?
        let version: String?
    }

    struct Runtime: Equatable {
        let path: String
        let source: Source
        let version: String?
    }

    enum Source: String {
        case envOverride = "CODEX_CLI_PATH"
        case userInstall = "user-install"
        case desktopBundle = "desktop-bundle"
        case packageManager = "package-manager"
        case path = "PATH"
    }

    enum DiscoveryError: Swift.Error, CustomStringConvertible {
        case cliNotFound(searched: [String])

        var description: String {
            switch self {
            case .cliNotFound(let searched):
                let list = searched.map { "  - \($0)" }.joined(separator: "\n")
                return "未找到可用的 Codex CLI。已检查：\n\(list)\n请安装 Codex，或通过 CODEX_CLI_PATH 指定路径。"
            }
        }
    }

    // MARK: - Desktop app

    /// 已知的官方 bundle ID，仅作为检索提示；最终以 Info.plist 为准。
    private static let knownBundleIdentifiers = ["com.openai.codex", "com.openai.chatgpt"]

    static func desktopAppCandidates(
        workspace: NSWorkspace = .shared,
        home: String = NSHomeDirectory()
    ) -> [URL] {
        var urls: [URL] = []

        func add(_ url: URL?) {
            guard let url else { return }
            let standardized = url.standardizedFileURL
            if !urls.contains(standardized) { urls.append(standardized) }
        }

        // 正在运行的 app 优先，避免装有多份时选错。只接受官方 bundle ID
        // 或明确的 app 名称，避免把 Dock Extra / Computer Use 当成主 app。
        for app in workspace.runningApplications {
            guard let url = app.bundleURL else { continue }
            let id = app.bundleIdentifier ?? ""
            let name = url.lastPathComponent
            if knownBundleIdentifiers.contains(id) ||
                name == "ChatGPT.app" || name == "Codex.app" ||
                name == "ChatGPT Beta.app" || name == "Codex Beta.app" {
                add(url)
            }
        }

        for id in knownBundleIdentifiers {
            for url in workspace.urlsForApplications(withBundleIdentifier: id) {
                add(url)
            }
        }

        for path in [
            "/Applications/ChatGPT.app",
            "/Applications/Codex.app",
            home + "/Applications/ChatGPT.app",
            home + "/Applications/Codex.app"
        ] {
            add(URL(fileURLWithPath: path))
        }

        return urls
    }

    static func discoverDesktopApp(
        workspace: NSWorkspace = .shared,
        home: String = NSHomeDirectory()
    ) -> DesktopApp? {
        for url in desktopAppCandidates(workspace: workspace, home: home) {
            guard let app = parseDesktopApp(at: url),
                  looksLikeOfficialDesktopApp(app) else { continue }
            return app
        }
        return nil
    }

    /// 主 app 必须带 Codex CLI 资源，或名称精确为 ChatGPT/Codex。
    /// 这排除 Dock Extra、Computer Use、Safari 自动填充等 helper。
    static func looksLikeOfficialDesktopApp(_ app: DesktopApp) -> Bool {
        guard !app.bundleIdentifier.hasPrefix("com.apple."),
              !app.bundleIdentifier.hasPrefix("com.codexreset.") else { return false }
        let resources = app.bundleURL.appendingPathComponent("Contents/Resources")
        let fm = FileManager.default
        let hasCodexResources =
            fm.fileExists(atPath: resources.appendingPathComponent("codex-cli").path) ||
            fm.fileExists(atPath: resources.appendingPathComponent("codex").path)
        let normalized = app.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let exactName = normalized == "chatgpt" || normalized == "codex"
        return app.bundleIdentifier.hasPrefix("com.openai.") && (hasCodexResources || exactName)
    }

    /// 读取桌面 app 内 `codex-cli/codex-package.json` 的 entrypoint，
    /// 并确保解析结果没有逃出包目录。新版桌面端会随版本改内部布局，
    /// 清单比硬编码路径更可靠。
    static func manifestCLIPath(for app: DesktopApp) -> String? {
        let packageDir = app.bundleURL
            .appendingPathComponent("Contents/Resources/codex-cli")
            .standardizedFileURL
        let manifest = packageDir.appendingPathComponent("codex-package.json")
        guard let data = try? Data(contentsOf: manifest),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entrypoint = obj["entrypoint"] as? String,
              !entrypoint.isEmpty,
              !entrypoint.hasPrefix("/") else { return nil }
        let resolved = packageDir.appendingPathComponent(entrypoint)
            .standardizedFileURL.resolvingSymlinksInPath()
        let packageResolved = packageDir.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(packageResolved.path + "/") else { return nil }
        return FileManager.default.isExecutableFile(atPath: resolved.path) ? resolved.path : nil
    }

    /// 解析任意 `.app` bundle。单独暴露以便用临时 fixture 测试。
    static func parseDesktopApp(at url: URL) -> DesktopApp? {
        guard let bundle = Bundle(url: url),
              let identifier = bundle.bundleIdentifier,
              !identifier.isEmpty else { return nil }
        let info = bundle.infoDictionary ?? [:]
        let displayName = (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
        let processName = (info["CFBundleName"] as? String)
            ?? (info["CFBundleDisplayName"] as? String)
            ?? url.deletingPathExtension().lastPathComponent
        var schemes: [String] = []
        if let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]] {
            for type in urlTypes {
                for scheme in (type["CFBundleURLSchemes"] as? [String]) ?? [] {
                    if !schemes.contains(scheme) { schemes.append(scheme) }
                }
            }
        }
        let scheme = schemes.contains("codex") ? "codex" : schemes.first
        let shortVersion = info["CFBundleShortVersionString"] as? String
        let buildVersion = info["CFBundleVersion"] as? String
        let version = [shortVersion, buildVersion].compactMap { $0 }.first
        return DesktopApp(
            bundleURL: url,
            bundleIdentifier: identifier,
            displayName: displayName,
            processName: processName,
            urlScheme: scheme,
            version: version
        )
    }

    // MARK: - CLI

    /// 候选路径按优先级排序；纯函数，便于测试。
    static func cliCandidates(environment: [String: String] = ProcessInfo.processInfo.environment,
                              home: String = NSHomeDirectory(),
                              desktopApp: DesktopApp? = nil,
                              pathEnvironment: String? = nil) -> [(path: String, source: Source)] {
        var result: [(String, Source)] = []
        var seen = Set<String>()

        func add(_ raw: String?, _ source: Source) {
            guard let raw, !raw.isEmpty else { return }
            let expanded = (raw as NSString).expandingTildeInPath
            let path = URL(fileURLWithPath: expanded).standardizedFileURL.path
            guard seen.insert(path).inserted else { return }
            result.append((path, source))
        }

        add(environment["CODEX_CLI_PATH"], .envOverride)
        add(home + "/.local/bin/codex", .userInstall)
        add(home + "/.codex/packages/standalone/current/bin/codex", .userInstall)
        add(home + "/.npm-global/bin/codex", .userInstall)
        add(home + "/.volta/bin/codex", .userInstall)
        add(home + "/.bun/bin/codex", .userInstall)
        add(home + "/bin/codex", .userInstall)

        if let app = desktopApp {
            add(manifestCLIPath(for: app), .desktopBundle)
            let resources = app.bundleURL.appendingPathComponent("Contents/Resources")
            add(resources.appendingPathComponent("codex-cli/CodexCLI.app/Contents/MacOS/codex").path, .desktopBundle)
            add(resources.appendingPathComponent("codex-cli/bin/codex").path, .desktopBundle)
            add(resources.appendingPathComponent("codex").path, .desktopBundle)
        }

        for path in [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/MacOS/codex",
            home + "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            home + "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            home + "/Applications/Codex.app/Contents/Resources/codex",
            home + "/Applications/Codex.app/Contents/MacOS/codex"
        ] {
            add(path, .desktopBundle)
        }

        add("/opt/homebrew/bin/codex", .packageManager)
        add("/usr/local/bin/codex", .packageManager)
        add("/usr/local/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex", .packageManager)
        add("/opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex", .packageManager)
        add(home + "/.npm-global/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex", .packageManager)

        let pathValue = pathEnvironment ?? environment["PATH"] ?? ""
        for dir in pathValue.split(separator: ":") where !dir.isEmpty {
            add(String(dir) + "/codex", .path)
        }

        return result
    }

    static func discoverCLI(environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: String = NSHomeDirectory(),
                            desktopApp: DesktopApp? = nil,
                            fileManager: FileManager = .default,
                            probeVersion: Bool = true,
                            candidatePaths: [(path: String, source: Source)]? = nil) -> Result<Runtime, DiscoveryError> {
        let candidates = candidatePaths ?? cliCandidates(environment: environment, home: home, desktopApp: desktopApp)
        let executable = candidates.first { fileManager.isExecutableFile(atPath: $0.path) }
        guard let executable else {
            return .failure(.cliNotFound(searched: candidates.map(\.path)))
        }
        let version = probeVersion ? version(at: executable.path) : nil
        return .success(Runtime(path: executable.path, source: executable.source, version: version))
    }

    /// 执行 `<codex> --version`，带超时，避免异常二进制挂住启动流程。
    static func version(at path: String, timeout: TimeInterval = 5) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = ["--version"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }
}
