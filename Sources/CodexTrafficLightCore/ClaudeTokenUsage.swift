import Foundation

public struct ClaudeDailyTokens: Codable, Equatable, Sendable {
    public var day: String
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var cacheWriteInputTokens: Int
    public var outputTokens: Int
    public var totalTokens: Int
}

public struct ClaudeCollectResult: Equatable, Sendable {
    public var rows: [ClaudeDailyTokens]
    public var filesMatched: Int
    public var filesParsed: Int
    public var filesFailed: Int
    public var lastErrorCode: String?

    public init(
        rows: [ClaudeDailyTokens],
        filesMatched: Int = 0,
        filesParsed: Int = 0,
        filesFailed: Int = 0,
        lastErrorCode: String? = nil
    ) {
        self.rows = rows
        self.filesMatched = filesMatched
        self.filesParsed = filesParsed
        self.filesFailed = filesFailed
        self.lastErrorCode = lastErrorCode
    }
}

/// Reads usage metadata only. Conversation text and project paths never leave this Mac.
public struct ClaudeTokenUsageCollector {
    private struct Message: Codable {
        var day: String
        var input: Int
        var cached: Int
        var written: Int
        var output: Int
        var total: Int { input + cached + written + output }
    }

    private struct CachedFile: Codable {
        var signature: String
        var messages: [String: Message]
        var failed: Bool? = nil
        var errorCode: String? = nil
    }

    private struct ParseFileResult {
        var messages: [String: Message]
        var failed: Bool
        var errorCode: String?
    }

    public init() {}

    public static func t3ProviderRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let providers = home.appendingPathComponent(".t3/providers", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: providers, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { entry in
            let projects = entry.appendingPathComponent("projects", isDirectory: true)
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: projects.path, isDirectory: &isDir) && isDir.boolValue ? projects : nil
        }
    }

    public func collect(
        root: URL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path)
            .appendingPathComponent("projects"),
        extraRoots: [URL] = [],
        days: Int = 365,
        cacheURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".wanhe-codex-token/claude-usage-cache.json")
    ) -> [ClaudeDailyTokens] {
        collectWithStats(root: root, extraRoots: extraRoots, days: days, cacheURL: cacheURL).rows
    }

    public func collectWithStats(
        root: URL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude").path)
            .appendingPathComponent("projects"),
        extraRoots: [URL] = [],
        days: Int = 365,
        cacheURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".wanhe-codex-token/claude-usage-cache.json")
    ) -> ClaudeCollectResult {
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let old = (try? Data(contentsOf: cacheURL)).flatMap { try? JSONDecoder().decode([String: CachedFile].self, from: $0) } ?? [:]
        let earliestDay = dayString(cutoff)
        var next: [String: CachedFile] = [:]
        var messages: [String: Message] = [:]
        var filesMatched = 0
        var filesParsed = 0
        var filesFailed = 0
        var lastErrorCode: String?
        for scanRoot in [root] + extraRoots {
            guard let files = FileManager.default.enumerator(at: scanRoot, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]) else { continue }
            for case let file as URL in files where file.pathExtension == "jsonl" {
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      values.isRegularFile == true, (values.contentModificationDate ?? .distantPast) >= cutoff else { continue }
                filesMatched += 1
                let signature = "\(days):\(values.fileSize ?? 0):\((values.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
                let entry: CachedFile
                if let cached = old[file.path], cached.signature == signature {
                    entry = cached
                    next[file.path] = entry
                    if cached.failed == true {
                        filesFailed += 1
                        if lastErrorCode == nil {
                            lastErrorCode = cached.errorCode ?? "parse_failed"
                        }
                    } else {
                        filesParsed += 1
                    }
                } else {
                    let parsed = parse(file: file, cutoff: cutoff)
                    if parsed.failed {
                        filesFailed += 1
                        if lastErrorCode == nil {
                            lastErrorCode = parsed.errorCode ?? "read_failed"
                        }
                        if !parsed.messages.isEmpty {
                            // Cache valid messages and failure status by file signature so
                            // historical files with occasional bad lines are not re-read every 5 min.
                            entry = CachedFile(
                                signature: signature,
                                messages: parsed.messages,
                                failed: true,
                                errorCode: parsed.errorCode ?? "parse_failed"
                            )
                            next[file.path] = entry
                        } else if let fallback = old[file.path] {
                            entry = fallback
                            next[file.path] = fallback
                        } else {
                            continue
                        }
                    } else {
                        entry = CachedFile(signature: signature, messages: parsed.messages)
                        next[file.path] = entry
                        filesParsed += 1
                    }
                }
                for (id, message) in entry.messages where message.day >= earliestDay {
                    if message.total > (messages[id]?.total ?? -1) { messages[id] = message }
                }
            }
        }
        if let data = try? JSONEncoder().encode(next) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: [.atomic])
        }
        var daily: [String: ClaudeDailyTokens] = [:]
        for message in messages.values {
            var row = daily[message.day] ?? ClaudeDailyTokens(day: message.day, inputTokens: 0, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 0, totalTokens: 0)
            row.inputTokens += message.input
            row.cachedInputTokens += message.cached
            row.cacheWriteInputTokens += message.written
            row.outputTokens += message.output
            row.totalTokens += message.total
            daily[message.day] = row
        }
        return ClaudeCollectResult(
            rows: daily.values.sorted { $0.day < $1.day },
            filesMatched: filesMatched,
            filesParsed: filesParsed,
            filesFailed: filesFailed,
            lastErrorCode: lastErrorCode
        )
    }

    private func parse(file: URL, cutoff: Date) -> ParseFileResult {
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return ParseFileResult(messages: [:], failed: true, errorCode: "read_failed")
        }
        defer { try? handle.close() }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let dayFormatter = DateFormatter()
        dayFormatter.calendar = Calendar(identifier: .gregorian)
        dayFormatter.locale = Locale(identifier: "en_CA")
        dayFormatter.timeZone = TimeZone(identifier: "Asia/Hong_Kong")
        dayFormatter.dateFormat = "yyyy-MM-dd"
        var result: [String: Message] = [:]
        var pending = Data()
        var nonEmptyLines = 0
        var validJSONLines = 0
        var hadNewline = false
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 64 * 1024)
            } catch {
                return ParseFileResult(messages: [:], failed: true, errorCode: "read_failed")
            }
            guard let chunk, !chunk.isEmpty else { break }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                hadNewline = true
                let line = pending.subdata(in: pending.startIndex..<newline)
                if let valid = readLine(line, cutoff: cutoff, iso: iso, dayFormatter: dayFormatter, into: &result) {
                    nonEmptyLines += 1
                    if valid { validJSONLines += 1 }
                }
                pending.removeSubrange(pending.startIndex...newline)
            }
        }
        if !pending.isEmpty,
           let valid = readLine(pending, cutoff: cutoff, iso: iso, dayFormatter: dayFormatter, into: &result) {
            if valid {
                nonEmptyLines += 1
                validJSONLines += 1
            } else if !hadNewline {
                // Only flag an unterminated invalid line when the entire file has no newline at all.
                // Trailing unterminated bytes after complete lines are treated as in-flight streaming output.
                nonEmptyLines += 1
            }
        }
        if nonEmptyLines > 0 && validJSONLines < nonEmptyLines {
            return ParseFileResult(messages: result, failed: true, errorCode: "parse_failed")
        }
        return ParseFileResult(messages: result, failed: false, errorCode: nil)
    }

    /// Returns `nil` for blank lines, `true` for valid JSON objects, `false` for invalid JSON lines.
    private func readLine(_ line: Data, cutoff: Date, iso: ISO8601DateFormatter, dayFormatter: DateFormatter, into result: inout [String: Message]) -> Bool? {
        guard let text = String(data: line, encoding: .utf8) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let item = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return false }
        guard text.contains("\"usage\""),
              item["type"] as? String == "assistant",
              let raw = item["message"] as? [String: Any],
              let id = raw["id"] as? String, !id.isEmpty,
              let usage = raw["usage"] as? [String: Any],
              let stamp = item["timestamp"] as? String,
              let date = iso.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp),
              date >= cutoff else { return true }
        func count(_ key: String) -> Int { max(0, (usage[key] as? NSNumber)?.intValue ?? 0) }
        let message = Message(day: dayFormatter.string(from: date), input: count("input_tokens"), cached: count("cache_read_input_tokens"), written: count("cache_creation_input_tokens"), output: count("output_tokens"))
        if message.total > (result[id]?.total ?? -1) { result[id] = message }
        return true
    }

    private func dayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_CA")
        formatter.timeZone = TimeZone(identifier: "Asia/Hong_Kong")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

}
