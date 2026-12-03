import Foundation
import Testing
@testable import CodexReset

@Suite("Codex runtime discovery")
struct CodexRuntimeTests {
    @Test("CLI candidate order prefers explicit override, user install, then desktop bundle")
    func candidateOrder() {
        let desktop = CodexRuntime.DesktopApp(
            bundleURL: URL(fileURLWithPath: "/Applications/ChatGPT.app"),
            bundleIdentifier: "com.openai.codex",
            displayName: "ChatGPT",
            processName: "ChatGPT",
            urlScheme: "codex",
            version: "1.0"
        )
        let list = CodexRuntime.cliCandidates(
            environment: ["CODEX_CLI_PATH": "/tmp/custom/codex", "PATH": "/usr/bin:/bin"],
            home: "/Users/example",
            desktopApp: desktop
        ).map(\.path)
        #expect(list.first == "/tmp/custom/codex")
        let userIndex = list.firstIndex(of: "/Users/example/.local/bin/codex")
        let desktopIndex = list.firstIndex(of: "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
        #expect(userIndex != nil)
        #expect(desktopIndex != nil)
        if let userIndex, let desktopIndex {
            #expect(userIndex < desktopIndex)
        }
        #expect(list.contains("/usr/bin/codex"))
        #expect(list.contains("/usr/local/bin/codex"))
    }

    @Test("Desktop app parsing reads bundle id, name, scheme and version")
    func parsesDesktopBundle() throws {
        let app = try makeFakeDesktopApp()
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        let parsed = try #require(CodexRuntime.parseDesktopApp(at: app))
        #expect(parsed.bundleIdentifier == "com.openai.codex")
        #expect(parsed.displayName == "ChatGPT")
        #expect(parsed.processName == "ChatGPT")
        #expect(parsed.urlScheme == "codex")
        #expect(parsed.version == "26.1")
        #expect(CodexRuntime.looksLikeOfficialDesktopApp(parsed))
        #expect(CodexRuntime.manifestCLIPath(for: parsed)?.hasSuffix("/codex-cli/bin/codex") == true)
    }

    @Test("Non-Codex helper bundles are rejected")
    func rejectsHelpers() {
        let dock = CodexRuntime.DesktopApp(
            bundleURL: URL(fileURLWithPath: "/System/Library/CoreServices/Dock.app/Contents/XPCServices/com.apple.dock.external.extra.arm64.xpc"),
            bundleIdentifier: "com.apple.dock.external.extra.arm64",
            displayName: "Dock Extra (ChatGPT.app)",
            processName: "Dock Extra (ChatGPT.app)",
            urlScheme: nil,
            version: "1.0"
        )
        #expect(!CodexRuntime.looksLikeOfficialDesktopApp(dock))
    }

    @Test("Discovery selects the first executable candidate")
    func resolvesExecutable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex")
        // Starting the candidate during discovery would create this file.
        try Data("#!/bin/sh\ntouch \"$0.opened\"\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let result = CodexRuntime.discoverCLI(
            environment: ["PATH": ""],
            home: root.path,
            candidatePaths: [
                (root.appendingPathComponent("missing").path, .envOverride),
                (executable.path, .userInstall)
            ]
        )
        switch result {
        case .success(let runtime):
            #expect(runtime.path == executable.path)
            #expect(runtime.source == .userInstall)
            #expect(!FileManager.default.fileExists(atPath: executable.path + ".opened"))
        case .failure(let error):
            Issue.record("Expected discovery to succeed: \(error)")
        }
    }

    @Test("Discovery reports searched locations when nothing is executable")
    func reportsSearchedLocations() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missingA = root.appendingPathComponent("missing-a").path
        let missingB = root.appendingPathComponent("missing-b").path
        let result = CodexRuntime.discoverCLI(
            environment: ["PATH": ""],
            home: root.path,
            candidatePaths: [(missingA, .envOverride), (missingB, .userInstall)]
        )
        switch result {
        case .success:
            Issue.record("Expected discovery to fail")
        case .failure(let error):
            guard case .cliNotFound(let searched) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(searched == [missingA, missingB])
        }
    }

    /// Creates a minimal .app bundle with the same manifest layout as ChatGPT.app.
    private func makeFakeDesktopApp() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("ChatGPT.app")
        let contents = app.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        let cli = resources.appendingPathComponent("codex-cli")
        let bin = cli.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.openai.codex",
            "CFBundleName": "ChatGPT",
            "CFBundleDisplayName": "ChatGPT",
            "CFBundleShortVersionString": "26.1",
            "CFBundleURLTypes": [["CFBundleURLSchemes": ["codex", "https"]]]
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contents.appendingPathComponent("Info.plist"))
        let manifest: [String: Any] = ["entrypoint": "bin/codex", "version": "0.173.0"]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest)
        try manifestData.write(to: cli.appendingPathComponent("codex-package.json"))
        let executable = bin.appendingPathComponent("codex")
        // Starting the candidate during discovery would create this file.
        try Data("#!/bin/sh\ntouch \"$0.opened\"\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return app
    }
}
