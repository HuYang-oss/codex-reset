import Foundation

/// Locates a usable Codex CLI without relying on the terminal environment that
/// happened to launch CodexReset. LaunchAgents and Finder launches have a very
/// small PATH, so the common install locations are probed explicitly.
enum CodexCLIResolver {
    struct Resolution: Equatable {
        let path: String
        let searched: [String]
    }

    enum ResolveError: Swift.Error, CustomStringConvertible {
        case notFound(searched: [String])

        var description: String {
            switch self {
            case .notFound(let searched):
                let list = searched.map { "  - \($0)" }.joined(separator: "\n")
                return "未找到可用的 Codex CLI。已检查：\n\(list)\n请安装 Codex，或通过 CODEX_CLI_PATH 指定路径。"
            }
        }
    }

    /// Candidate paths in priority order. Pure enough to unit test.
    static func candidates(environment: [String: String] = ProcessInfo.processInfo.environment,
                           home: String = NSHomeDirectory(),
                           pathEnvironment: String? = nil) -> [String] {
        var result: [String] = []
        func add(_ raw: String?) {
            guard let raw, !raw.isEmpty else { return }
            let expanded = (raw as NSString).expandingTildeInPath
            let path = URL(fileURLWithPath: expanded).standardizedFileURL.path
            if !result.contains(path) { result.append(path) }
        }

        // Explicit override wins. If it is stale we keep searching instead of
        // failing the whole app.
        add(environment["CODEX_CLI_PATH"])

        // User-level installs.
        add(home + "/.local/bin/codex")
        add(home + "/.codex/packages/standalone/current/bin/codex")
        add(home + "/.npm-global/bin/codex")
        add(home + "/.volta/bin/codex")
        add(home + "/.bun/bin/codex")
        add(home + "/bin/codex")

        // New ChatGPT desktop app. Prefer the native Mach-O binary over the
        // shell wrapper, which needs a working node on PATH.
        add("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        add("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
        add(home + "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        add(home + "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")

        // Older Codex desktop app bundles.
        add("/Applications/Codex.app/Contents/Resources/codex")
        add("/Applications/Codex.app/Contents/MacOS/codex")
        add(home + "/Applications/Codex.app/Contents/Resources/codex")
        add(home + "/Applications/Codex.app/Contents/MacOS/codex")

        // Package managers.
        add("/opt/homebrew/bin/codex")
        add("/usr/local/bin/codex")

        // npm vendor binary, used when the wrapper cannot find node.
        add("/usr/local/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex")
        add("/opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex")
        add(home + "/.npm-global/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex")

        // Last resort: whatever is on PATH (may be minimal under launchd).
        let pathValue = pathEnvironment ?? environment["PATH"] ?? ""
        for dir in pathValue.split(separator: ":") where !dir.isEmpty {
            add(String(dir) + "/codex")
        }

        return result
    }

    static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment,
                        home: String = NSHomeDirectory(),
                        fileManager: FileManager = .default,
                        candidatePaths: [String]? = nil) -> Result<Resolution, ResolveError> {
        let searched = candidatePaths ?? candidates(environment: environment, home: home)
        for path in searched where fileManager.isExecutableFile(atPath: path) {
            return .success(Resolution(path: path, searched: searched))
        }
        return .failure(.notFound(searched: searched))
    }
}
