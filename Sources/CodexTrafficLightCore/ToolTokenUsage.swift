import Foundation

public struct ToolDailyUsage: Codable, Equatable, Sendable {
    public var tool: String
    public var day: String
    // Input includes cached reads. Cache writes are additional; output includes reasoning.
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var cacheWriteInputTokens: Int
    public var outputTokens: Int
    public var totalTokens: Int { inputTokens + cacheWriteInputTokens + outputTokens }
    private enum CodingKeys: String, CodingKey { case tool, day, inputTokens, cachedInputTokens, cacheWriteInputTokens, outputTokens, totalTokens }
    public init(tool: String, day: String, inputTokens: Int, cachedInputTokens: Int, cacheWriteInputTokens: Int, outputTokens: Int) {
        self.tool = tool; self.day = day; self.inputTokens = inputTokens; self.cachedInputTokens = cachedInputTokens
        self.cacheWriteInputTokens = cacheWriteInputTokens; self.outputTokens = outputTokens
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(tool: try c.decode(String.self, forKey: .tool), day: try c.decode(String.self, forKey: .day), inputTokens: try c.decode(Int.self, forKey: .inputTokens), cachedInputTokens: try c.decode(Int.self, forKey: .cachedInputTokens), cacheWriteInputTokens: try c.decode(Int.self, forKey: .cacheWriteInputTokens), outputTokens: try c.decode(Int.self, forKey: .outputTokens))
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(tool, forKey: .tool); try c.encode(day, forKey: .day)
        try c.encode(inputTokens, forKey: .inputTokens); try c.encode(cachedInputTokens, forKey: .cachedInputTokens)
        try c.encode(cacheWriteInputTokens, forKey: .cacheWriteInputTokens); try c.encode(outputTokens, forKey: .outputTokens)
        try c.encode(totalTokens, forKey: .totalTokens)
    }
}

/// Parses only usage metadata. No credentials, conversation text or directory paths are uploaded.
public struct ToolTokenUsageCollector {
    private struct CachedFile: Codable { var signature: String; var records: [String: ToolDailyUsage] }
    public init() {}

    // Desktop embeds its own Kimi Code runtime. Limit discovery to its session logs.
    static func kimiSessionRoots(home: URL, environment env: [String: String]) -> [URL] {
        let share = env["KIMI_SHARE_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let roots = [
            (share ?? home.appendingPathComponent(".kimi")).appendingPathComponent("sessions"),
            home.appendingPathComponent(".kimi-code/sessions"),
            home.appendingPathComponent("Library/Application Support/kimi-desktop/daimon-share/daimon/runtime/kimi-code/home/sessions")
        ]
        var seen = Set<String>()
        return roots.filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
    }
    static func grokSessionRoots(home: URL, environment env: [String: String]) -> [URL] {
        let grokHome = env["GROK_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".grok", isDirectory: true)
        let grokBotHome = env["GROKBOT_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".grokbot", isDirectory: true)
        var candidates = [grokHome.appendingPathComponent("sessions", isDirectory: true)]
        let botSessions = grokBotHome.appendingPathComponent("sessions", isDirectory: true)
        if FileManager.default.fileExists(atPath: botSessions.path) {
            candidates.append(botSessions)
        } else if FileManager.default.fileExists(atPath: grokBotHome.path) {
            candidates.append(grokBotHome)
        }
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
    }

    public func collect(
        home: URL = FileManager.default.homeDirectoryForCurrentUser, now: Date = Date(),
        environment env: [String: String] = ProcessInfo.processInfo.environment
    ) -> [ToolDailyUsage] {
        collectWithHealth(home: home, now: now, environment: env, memberships: nil, manual: false).rows
    }

    public func collectWithHealth(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        environment env: [String: String] = ProcessInfo.processInfo.environment,
        memberships: [String: ToolMembership]? = nil,
        manual: Bool = false
    ) -> (rows: [ToolDailyUsage], health: CollectorHealthReport) {
        let cache = home.appendingPathComponent(".wanhe-codex-token/tool-usage-cache.json")
        let old = (try? Data(contentsOf: cache)).flatMap { try? JSONDecoder().decode([String: CachedFile].self, from: $0) } ?? [:]
        var next: [String: CachedFile] = [:]
        var records: [String: ToolDailyUsage] = [:]
        var geminiJSONLEvents: Set<String> = []
        let geminiHome = configuredHome(env["GEMINI_CLI_HOME"], fallback: home)
        let kimiRoots = Self.kimiSessionRoots(home: home, environment: env)
        let grokRoots = Self.grokSessionRoots(home: home, environment: env)
        let geminiRoots = CodingCLITokenUsage.geminiChatRoots(home: geminiHome)
        let museRoot = URL(fileURLWithPath: env["XDG_DATA_HOME"] ?? home.appendingPathComponent(".local/share").path).appendingPathComponent("muse/sessions")
        let claudeMainRoot = URL(fileURLWithPath: env["CLAUDE_CONFIG_DIR"] ?? home.appendingPathComponent(".claude").path).appendingPathComponent("projects")
        let claudeExtraRoots = ClaudeTokenUsageCollector.t3ProviderRoots(home: home)

        var rawDiagnostics: [String: RawToolDiagnostic] = [:]
        for (tool, dirs) in [
            ("kimi", kimiRoots),
            ("grok", grokRoots),
            ("gemini", geminiRoots.isEmpty ? [geminiHome.appendingPathComponent(".gemini/tmp")] : geminiRoots),
            ("claude", [claudeMainRoot] + claudeExtraRoots)
        ] {
            let scan = CollectorHealthReport.scanExtensionCounts(in: dirs)
            rawDiagnostics[tool] = RawToolDiagnostic(dirFound: scan.dirFound, extCounts: scan.extCounts)
        }

        let roots = kimiRoots.map { ("kimi", $0) }
            + [("muse", museRoot)]
            + grokRoots.map { ("grok", $0) }
            + geminiRoots.map { ("gemini", $0) }
        let cutoff = now.addingTimeInterval(-365 * 86400)
        let cutoffDay = day(cutoff)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        var grokDirsWithUpdates = Set<String>()
        var grokFallbackUsageFiles: [URL] = []

        for (tool, root) in roots {
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys)) else { continue }
            for case let file as URL in files {
                if tool == "grok", file.lastPathComponent == "usage.json" {
                    if let v = try? file.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true,
                       (v.contentModificationDate ?? .distantPast) >= cutoff {
                        grokFallbackUsageFiles.append(file)
                    }
                    continue
                }
                guard matches(file: file, tool: tool) else { continue }
                guard let v = try? file.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true,
                      (v.contentModificationDate ?? .distantPast) >= cutoff else { continue }
                rawDiagnostics[tool]?.filesMatched += 1
                let signature = "v4-365:\(v.fileSize ?? 0):\((v.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
                let codingCLI = tool == "gemini" || tool == "grok"
                let cacheKey = codingCLI || tool == "kimi" ? tool + ":" + CodingCLITokenUsage.hash(file.path) : file.path
                let entry: CachedFile
                if let cached = old[cacheKey], cached.signature == signature {
                    entry = cached
                } else if codingCLI {
                    let stats = CodingCLITokenUsage.readWithStats(file, tool: tool, cutoff: cutoff, now: now, day: day)
                    rawDiagnostics[tool]?.adjustedRecords += stats.adjustedCount
                    entry = CachedFile(signature: signature, records: stats.records)
                } else {
                    entry = CachedFile(signature: signature, records: parse(file: file, root: root, tool: tool, cutoff: cutoff, now: now))
                }
                rawDiagnostics[tool]?.filesParsed += 1
                next[cacheKey] = entry
                if tool == "grok", !entry.records.isEmpty {
                    grokDirsWithUpdates.insert(file.deletingLastPathComponent().resolvingSymlinksInPath().path)
                }
                for (id, row) in entry.records where row.day >= cutoffDay {
                    if tool == "gemini" {
                        // Resuming a legacy session migrates to JSONL. Prefer its updated
                        // message when both the legacy and migrated copy still exist.
                        if file.pathExtension == "jsonl" {
                            if geminiJSONLEvents.insert(id).inserted {
                                records[id] = row
                                continue
                            }
                        } else if geminiJSONLEvents.contains(id) {
                            continue
                        }
                    }
                    if row.totalTokens > (records[id]?.totalTokens ?? -1) { records[id] = row }
                }
            }
        }

        // Fallback to Grok usage.json when updates.jsonl is missing or yielded no turn_completed rows.
        for file in grokFallbackUsageFiles {
            let dirKey = file.deletingLastPathComponent().resolvingSymlinksInPath().path
            if grokDirsWithUpdates.contains(dirKey) { continue }
            guard let v = try? file.resourceValues(forKeys: keys) else { continue }
            rawDiagnostics["grok"]?.filesMatched += 1
            let signature = "v4-usage-json:\(v.fileSize ?? 0):\((v.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
            let cacheKey = "grok-usage:" + CodingCLITokenUsage.hash(file.path)
            let entry: CachedFile
            if let cached = old[cacheKey], cached.signature == signature {
                entry = cached
            } else {
                let stats = CodingCLITokenUsage.readGrokUsageJSON(file, cutoff: cutoff, now: now, day: day)
                rawDiagnostics["grok"]?.adjustedRecords += stats.adjustedCount
                entry = CachedFile(signature: signature, records: stats.records)
            }
            rawDiagnostics["grok"]?.filesParsed += 1
            next[cacheKey] = entry
            for (id, row) in entry.records where row.day >= cutoffDay {
                if row.totalTokens > (records[id]?.totalTokens ?? -1) { records[id] = row }
            }
        }

        if let data = try? JSONEncoder().encode(next) {
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
        }
        var daily: [String: ToolDailyUsage] = [:]
        for row in records.values {
            let key = row.tool + row.day
            var sum = daily[key] ?? ToolDailyUsage(tool: row.tool, day: row.day, inputTokens: 0, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 0)
            sum.inputTokens += row.inputTokens; sum.cachedInputTokens += row.cachedInputTokens
            sum.cacheWriteInputTokens += row.cacheWriteInputTokens; sum.outputTokens += row.outputTokens
            daily[key] = sum
        }

        // Merge Grok sessions from Zouzhe statev2.sqlite (non-destructive, takes larger daily total).
        let grokZouzhe = ZouzheTokenUsageCollector().collectGrok(home: home, now: now)
        for row in grokZouzhe {
            let key = "grok" + row.day
            if row.totalTokens > (daily[key]?.totalTokens ?? -1) {
                daily[key] = row
            }
        }

        let claude = ClaudeTokenUsageCollector().collect(
            root: claudeMainRoot,
            extraRoots: claudeExtraRoots,
            cacheURL: home.appendingPathComponent(".wanhe-codex-token/claude-usage-cache.json")
        )
        if !claude.isEmpty, var claudeDiag = rawDiagnostics["claude"] {
            claudeDiag.filesParsed = max(claudeDiag.filesParsed, 1)
            claudeDiag.filesMatched = max(claudeDiag.filesMatched, 1)
            rawDiagnostics["claude"] = claudeDiag
        }
        var nativeSessions: [String: Int] = [:]
        let antigravityResult = AntigravityUsageCollector().collectWithDiagnostics(home: home, now: now) { session, tokens in
            nativeSessions[session] = max(nativeSessions[session] ?? 0, tokens)
        }
        let antigravityNative = antigravityResult.rows
        var agDiag = antigravityResult.diagnostic
        let antigravityZouzhe = ZouzheTokenUsageCollector().collect(
            home: home, now: now, nativeSessions: nativeSessions
        )
        var antigravityByDay: [String: ToolDailyUsage] = [:]
        for row in antigravityZouzhe {
            antigravityByDay[row.day] = row
        }
        for row in antigravityNative {
            if row.totalTokens >= (antigravityByDay[row.day]?.totalTokens ?? -1) {
                antigravityByDay[row.day] = row
            }
        }
        let antigravity = antigravityByDay.values.sorted { $0.day < $1.day }
        if !antigravity.isEmpty && agDiag.lastErrorCode == "proto_zero" {
            agDiag.lastErrorCode = nil
            agDiag.lastErrorSummary = nil
        }
        rawDiagnostics["antigravity"] = agDiag

        let extraTools = ExtraToolTokenUsageCollector().collect(home: home, now: now, environment: env)
        for row in extraTools {
            let key = row.tool + row.day
            var sum = daily[key] ?? ToolDailyUsage(tool: row.tool, day: row.day, inputTokens: 0, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 0)
            sum.inputTokens += row.inputTokens; sum.cachedInputTokens += row.cachedInputTokens
            sum.cacheWriteInputTokens += row.cacheWriteInputTokens; sum.outputTokens += row.outputTokens
            daily[key] = sum
        }
        let combined = (Array(daily.values)
            + claude.map { ToolDailyUsage(tool: "claude", day: $0.day, inputTokens: $0.inputTokens + $0.cachedInputTokens, cachedInputTokens: $0.cachedInputTokens, cacheWriteInputTokens: $0.cacheWriteInputTokens, outputTokens: $0.outputTokens) }
            + antigravity)
            .filter { $0.totalTokens > 0 }
            .sorted { ($0.day, $0.tool) < ($1.day, $1.tool) }

        let health = CollectorHealthReport.build(
            now: now,
            manual: manual,
            toolDailyUsage: combined,
            memberships: memberships,
            rawDiagnostics: rawDiagnostics
        )
        return (combined, health)
    }
    private func configuredHome(_ value: String?, fallback: URL) -> URL {
        guard let value, !value.isEmpty else { return fallback }
        return URL(fileURLWithPath: value, isDirectory: true)
    }
    private func matches(file: URL, tool: String) -> Bool {
        switch tool {
        case "gemini": return ["json", "jsonl"].contains(file.pathExtension)
        case "grok": return file.lastPathComponent == "updates.jsonl"
        case "kimi": return file.lastPathComponent == "wire.jsonl"
        default: return file.lastPathComponent == "session.jsonl"
        }
    }
    private func parse(file: URL, root: URL, tool: String, cutoff: Date, now: Date) -> [String: ToolDailyUsage] {
        guard let h = try? FileHandle(forReadingFrom: file) else { return [:] }
        defer { try? h.close() }
        // Desktop logs can omit agentId. Mirrored copies retain the same relative session path.
        let relative = file.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        let fileID = tool == "kimi" ? CodingCLITokenUsage.hash(relative) : file.resolvingSymlinksInPath().path
        var pending = Data(), result: [String: ToolDailyUsage] = [:]
        var lineIndex = 0
        func read(_ line: Data) {
            lineIndex += 1
            guard let text = String(data: line, encoding: .utf8),
                  text.contains(tool == "muse" ? "model_completed" : "usage"),
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
            var items = [obj]
            if tool == "muse", let children = obj["children"] as? [[String: Any]] {
                items = children.compactMap { child in (child["record_json"] as? String)?.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
            }
            let fallback = tool == "kimi" ? fileID : fileID + ":" + String(lineIndex)
            for item in items {
                guard let (id, date, row) = parseRecord(item, tool: tool, fallbackID: fallback), date >= cutoff, date <= now else { continue }
                if row.totalTokens > (result[id]?.totalTokens ?? -1) { result[id] = row }
            }
        }
        while let chunk = try? h.read(upToCount: 65536), !chunk.isEmpty {
            pending.append(chunk)
            while let n = pending.firstIndex(of: 10) { read(pending.subdata(in: pending.startIndex..<n)); pending.removeSubrange(pending.startIndex...n) }
        }
        // Do not parse an unfinished tail while the agent is writing it.
        return result
    }
    func parseRecord(_ item: [String: Any], tool: String, fallbackID: String) -> (String, Date, ToolDailyUsage)? {
        func n(_ o: [String: Any], _ k: String) -> Int {
            guard let number = o[k] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...1_000_000_000_000).contains(number.intValue), Double(number.intValue) == number.doubleValue else { return 0 }
            return number.intValue
        }
        var usage: [String: Any], date: Date, id = fallbackID
        var input = 0, cached = 0, write = 0, output = 0
        if tool == "muse" {
            guard item["payload_type"] as? String == "runtime.session", let payload = item["payload"] as? [String: Any],
                  let event = payload["event"] as? [String: Any], event["kind"] as? String == "model_completed",
                  let raw = event["usage"] as? [String: Any], let stamp = item["recorded_at"] as? NSNumber else { return nil }
            usage = raw; date = Date(timeIntervalSince1970: stamp.doubleValue / 1_000_000)
            let stream = item["stream"] as? [String: Any]
            id = (item["id"] as? String) ?? ((stream?["id"] as? String).map { $0 + ":" + String(n(item, "sequence")) } ?? fallbackID)
            input = n(usage, "input_tokens"); cached = min(input, max(n(usage, "cache_read_tokens"), n(usage, "cached_tokens")))
            write = n(usage, "cache_write_tokens"); output = n(usage, "output_tokens")
        } else if item["type"] as? String == "usage.record" {
            guard item["usageScope"] as? String == "turn", let raw = item["usage"] as? [String: Any], let time = item["time"] as? NSNumber else { return nil }
            usage = raw; date = Date(timeIntervalSince1970: time.doubleValue / 1000)
            cached = n(usage, "inputCacheRead"); input = n(usage, "inputOther") + cached
            write = n(usage, "inputCacheCreation"); output = n(usage, "output")
            if let agent = item["agentId"] as? String, !agent.isEmpty { id = agent + ":" + time.stringValue }
        } else {
            guard let message = item["message"] as? [String: Any], message["type"] as? String == "StatusUpdate",
                  let payload = message["payload"] as? [String: Any], let raw = payload["token_usage"] as? [String: Any], let time = item["timestamp"] as? NSNumber else { return nil }
            usage = raw; date = Date(timeIntervalSince1970: time.doubleValue)
            cached = n(usage, "input_cache_read"); input = n(usage, "input_other") + cached
            write = n(usage, "input_cache_creation"); output = n(usage, "output")
            if let messageID = payload["message_id"] as? String, !messageID.isEmpty { id = messageID }
        }
        if tool == "kimi", id == fallbackID {
            id = "\(fallbackID):\(date.timeIntervalSince1970):\(input):\(cached):\(write):\(output)"
        }
        if tool == "kimi" { id = CodingCLITokenUsage.hash(id) }
        let row = ToolDailyUsage(tool: tool, day: day(date), inputTokens: input, cachedInputTokens: cached, cacheWriteInputTokens: write, outputTokens: output)
        return row.totalTokens > 0 ? (tool + ":" + id, date, row) : nil
    }
    private func day(_ date: Date) -> String {
        SharedDateFormatters.shared.shanghaiDay.string(from: date)
    }
}
