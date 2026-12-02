import Foundation

struct StoredLogEntry: Codable, Equatable {
    let timestamp: Date
    let zh: String
    let en: String
}

/// 本地活动日志：按天写入 JSONL，只保留最近 7 天。
/// 目录 0700、文件 0600；日志可能含对话标题和项目路径，不外传。
final class ActivityLogStore {
    let directoryURL: URL
    private let retentionDays: Int
    private let fileManager: FileManager

    init(directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/CodexReset"),
         retentionDays: Int = 7,
         fileManager: FileManager = .default) {
        self.directoryURL = directoryURL
        self.retentionDays = max(1, retentionDays)
        self.fileManager = fileManager
    }

    func append(_ entry: StoredLogEntry, now: Date = Date()) throws {
        try ensureDirectory()
        let file = fileURL(for: now)
        if !fileManager.fileExists(atPath: file.path) {
            fileManager.createFile(atPath: file.path, contents: nil,
                                   attributes: [.posixPermissions: 0o600])
        }
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var data = try JSONEncoder().encode(entry)
        data.append(0x0A)
        try handle.write(contentsOf: data)
        try? prune(now: now)
    }

    /// 按时间顺序返回最近 limit 条。
    func recent(limit: Int = 200, now: Date = Date()) throws -> [StoredLogEntry] {
        guard limit > 0, fileManager.fileExists(atPath: directoryURL.path) else { return [] }
        let files = try logFiles()
        var entries: [StoredLogEntry] = []
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            for line in data.split(separator: 0x0A) {
                if let entry = try? JSONDecoder().decode(StoredLogEntry.self, from: Data(line)) {
                    entries.append(entry)
                }
            }
        }
        entries.sort { $0.timestamp < $1.timestamp }
        return Array(entries.suffix(limit))
    }

    func prune(now: Date = Date()) throws {
        guard fileManager.fileExists(atPath: directoryURL.path) else { return }
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        for file in try logFiles() {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            let modified = values?.contentModificationDate ?? .distantPast
            if modified < cutoff {
                try? fileManager.removeItem(at: file)
            }
        }
    }

    private func ensureDirectory() throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: directoryURL.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw NSError(domain: "CodexReset.ActivityLog", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "日志路径不是目录"])
            }
        } else {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
        }
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
    }

    private func fileURL(for date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return directoryURL.appendingPathComponent("activity-\(formatter.string(from: date)).jsonl")
    }

    private func logFiles() throws -> [URL] {
        let files = try fileManager.contentsOfDirectory(
            at: directoryURL, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        return files.filter {
            $0.lastPathComponent.hasPrefix("activity-") && $0.pathExtension == "jsonl"
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
