import Foundation
import Testing
@testable import CodexReset

@Suite("Codex CLI discovery")
struct CodexCLIResolverTests {
    @Test("Explicit path wins followed by user and ChatGPT installs")
    func candidateOrder() {
        let list = CodexCLIResolver.candidates(
            environment: ["CODEX_CLI_PATH": "/tmp/custom/codex", "PATH": "/usr/bin:/bin"],
            home: "/Users/example"
        )
        #expect(list.first == "/tmp/custom/codex")
        #expect(list.contains("/Users/example/.local/bin/codex"))
        #expect(list.contains("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"))
        #expect(list.contains("/usr/bin/codex"))
        #expect(list.contains("/usr/local/bin/codex"))
    }

    @Test("Resolver picks the first executable candidate")
    func resolvesExecutable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let missing = root.appendingPathComponent("missing")
        let result = CodexCLIResolver.resolve(candidatePaths: [missing.path, executable.path])
        switch result {
        case .success(let resolution):
            #expect(resolution.path == executable.path)
            #expect(resolution.searched == [missing.path, executable.path])
        case .failure:
            Issue.record("Expected the executable candidate to resolve")
        }
    }

    @Test("Resolver reports every searched location when nothing is executable")
    func reportsSearchedLocations() {
        let result = CodexCLIResolver.resolve(candidatePaths: ["/tmp/definitely-not-codex-a", "/tmp/definitely-not-codex-b"])
        switch result {
        case .success:
            Issue.record("Expected resolution to fail")
        case .failure(let error):
            guard case .notFound(let searched) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(searched == ["/tmp/definitely-not-codex-a", "/tmp/definitely-not-codex-b"])
        }
    }
}
