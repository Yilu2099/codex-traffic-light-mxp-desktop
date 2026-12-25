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
    private struct GrokUsageLedger: Codable {
        var lastDay: String
        var lastInput: Int
        var lastCached: Int
        var lastWrite: Int
        var lastOutput: Int
        var priorDaysInput: Int
        var priorDaysCached: Int
        var priorDaysWrite: Int
        var priorDaysOutput: Int
        var dailyRecords: [String: ToolDailyUsage]
    }

    private struct CachedFile: Codable {
        var signature: String
        var records: [String: ToolDailyUsage]
        var grokLedger: GrokUsageLedger? = nil
        var failed: Bool? = nil
        var errorCode: String? = nil
    }

    private struct ParseFileResult {
        var records: [String: ToolDailyUsage]
        var failed: Bool
        var errorCode: String?
    }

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
        manual: Bool = false,
        codexHealth: CollectorToolHealth? = nil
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
                    if cached.failed == true {
                        rawDiagnostics[tool]?.filesFailed += 1
                        if rawDiagnostics[tool]?.lastErrorCode == nil {
                            rawDiagnostics[tool]?.lastErrorCode = cached.errorCode ?? "parse_failed"
                        }
                    } else {
                        rawDiagnostics[tool]?.filesParsed += 1
                    }
                    next[cacheKey] = entry
                } else if codingCLI {
                    let stats = CodingCLITokenUsage.readWithStats(file, tool: tool, cutoff: cutoff, now: now, day: day)
                    rawDiagnostics[tool]?.adjustedRecords += stats.adjustedCount
                    if stats.failed {
                        rawDiagnostics[tool]?.filesFailed += 1
                        if rawDiagnostics[tool]?.lastErrorCode == nil {
                            rawDiagnostics[tool]?.lastErrorCode = stats.errorCode ?? "read_failed"
                        }
                        if !stats.records.isEmpty {
                            // Cache parsed valid rows and failure status by signature so mixed-corrupt
                            // history files are not re-read on every 5-minute sync.
                            entry = CachedFile(
                                signature: signature,
                                records: stats.records,
                                failed: true,
                                errorCode: stats.errorCode ?? "parse_failed"
                            )
                            next[cacheKey] = entry
                        } else if let fallback = old[cacheKey] {
                            entry = fallback
                            next[cacheKey] = fallback
                        } else {
                            continue
                        }
                    } else {
                        entry = CachedFile(signature: signature, records: stats.records)
                        rawDiagnostics[tool]?.filesParsed += 1
                        next[cacheKey] = entry
                    }
                } else {
                    let parsed = parse(file: file, root: root, tool: tool, cutoff: cutoff, now: now)
                    if parsed.failed {
                        rawDiagnostics[tool]?.filesFailed += 1
                        if rawDiagnostics[tool]?.lastErrorCode == nil {
                            rawDiagnostics[tool]?.lastErrorCode = parsed.errorCode ?? "read_failed"
                        }
                        if !parsed.records.isEmpty {
                            // Cache parsed valid rows and failure status by signature so mixed-corrupt
                            // history files are not re-read on every 5-minute sync.
                            entry = CachedFile(
                                signature: signature,
                                records: parsed.records,
                                failed: true,
                                errorCode: parsed.errorCode ?? "parse_failed"
                            )
                            next[cacheKey] = entry
                        } else if let fallback = old[cacheKey] {
                            entry = fallback
                            next[cacheKey] = fallback
                        } else {
                            continue
                        }
                    } else {
                        entry = CachedFile(signature: signature, records: parsed.records)
                        rawDiagnostics[tool]?.filesParsed += 1
                        next[cacheKey] = entry
                    }
                }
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
            let signature = "v5-usage-json:\(v.fileSize ?? 0):\((v.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
            let cacheKey = "grok-usage:" + CodingCLITokenUsage.hash(file.path)
            let entry: CachedFile
            if let cached = old[cacheKey], cached.signature == signature {
                entry = cached
                rawDiagnostics["grok"]?.filesParsed += 1
                next[cacheKey] = entry
            } else {
                let parsed = CodingCLITokenUsage.readGrokUsageJSONDetail(file, cutoff: cutoff, now: now, day: day)
                rawDiagnostics["grok"]?.adjustedRecords += parsed.adjustedCount
                if parsed.failed {
                    rawDiagnostics["grok"]?.filesFailed += 1
                    if rawDiagnostics["grok"]?.lastErrorCode == nil {
                        rawDiagnostics["grok"]?.lastErrorCode = parsed.errorCode ?? "read_failed"
                    }
                    if let fallback = old[cacheKey] {
                        entry = fallback
                        next[cacheKey] = fallback
                    } else {
                        continue
                    }
                } else if parsed.isPerTurnDated {
                    entry = CachedFile(signature: signature, records: parsed.turnRecords, grokLedger: nil)
                    rawDiagnostics["grok"]?.filesParsed += 1
                    next[cacheKey] = entry
                } else if let snapshotDay = parsed.snapshotDay, let totals = parsed.cumulativeTotals {
                    let updatedLedger = updateGrokUsageLedger(
                        previous: old[cacheKey]?.grokLedger,
                        snapshotDay: snapshotDay,
                        totals: totals
                    )
                    let ledgerRecords = recordsFromGrokLedger(updatedLedger, session: parsed.session)
                    entry = CachedFile(signature: signature, records: ledgerRecords, grokLedger: updatedLedger)
                    rawDiagnostics["grok"]?.filesParsed += 1
                    next[cacheKey] = entry
                } else {
                    entry = CachedFile(signature: signature, records: [:], grokLedger: old[cacheKey]?.grokLedger)
                    rawDiagnostics["grok"]?.filesParsed += 1
                    next[cacheKey] = entry
                }
            }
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

        // Add independent Grok sessions from Zouzhe statev2.sqlite on top of local CLI / Grok Bot usage.
        let grokZouzhe = ZouzheTokenUsageCollector().collectGrok(home: home, now: now)
        for row in grokZouzhe where row.totalTokens > 0 {
            let key = "grok" + row.day
            var sum = daily[key] ?? ToolDailyUsage(
                tool: "grok", day: row.day,
                inputTokens: 0, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 0
            )
            sum.inputTokens += row.inputTokens
            sum.cachedInputTokens += row.cachedInputTokens
            sum.cacheWriteInputTokens += row.cacheWriteInputTokens
            sum.outputTokens += row.outputTokens
            daily[key] = sum
        }

        let claudeResult = ClaudeTokenUsageCollector().collectWithStats(
            root: claudeMainRoot,
            extraRoots: claudeExtraRoots,
            cacheURL: home.appendingPathComponent(".wanhe-codex-token/claude-usage-cache.json")
        )
        let claude = claudeResult.rows
        if var claudeDiag = rawDiagnostics["claude"] {
            claudeDiag.filesMatched = claudeResult.filesMatched
            claudeDiag.filesParsed = claudeResult.filesParsed
            claudeDiag.filesFailed = claudeResult.filesFailed
            if let code = claudeResult.lastErrorCode {
                claudeDiag.lastErrorCode = code
            }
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

        var health = CollectorHealthReport.build(
            now: now,
            manual: manual,
            toolDailyUsage: combined,
            memberships: memberships,
            rawDiagnostics: rawDiagnostics
        )
        let codexHome = env["CODEX_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? home.appendingPathComponent(".codex", isDirectory: true)
        health.tools["codex"] = codexHealth ?? CollectorHealthReport.buildCodexHealth(
            codexHome: codexHome,
            now: now
        )
        return (combined, health)
    }

    private func updateGrokUsageLedger(
        previous: GrokUsageLedger?,
        snapshotDay: String,
        totals: ToolDailyUsage
    ) -> GrokUsageLedger {
        guard var ledger = previous else {
            return GrokUsageLedger(
                lastDay: snapshotDay,
                lastInput: totals.inputTokens,
                lastCached: totals.cachedInputTokens,
                lastWrite: totals.cacheWriteInputTokens,
                lastOutput: totals.outputTokens,
                priorDaysInput: 0,
                priorDaysCached: 0,
                priorDaysWrite: 0,
                priorDaysOutput: 0,
                dailyRecords: [snapshotDay: totals]
            )
        }

        let prevTotal = ledger.lastInput + ledger.lastWrite + ledger.lastOutput
        let newTotal = totals.totalTokens

        if snapshotDay == ledger.lastDay {
            if newTotal >= prevTotal {
                let dayInput = max(0, totals.inputTokens - ledger.priorDaysInput)
                let dayCached = min(dayInput, max(0, totals.cachedInputTokens - ledger.priorDaysCached))
                let dayWrite = max(0, totals.cacheWriteInputTokens - ledger.priorDaysWrite)
                let dayOutput = max(0, totals.outputTokens - ledger.priorDaysOutput)
                let row = ToolDailyUsage(
                    tool: "grok",
                    day: snapshotDay,
                    inputTokens: dayInput,
                    cachedInputTokens: dayCached,
                    cacheWriteInputTokens: dayWrite,
                    outputTokens: dayOutput
                )
                if row.totalTokens > 0 {
                    ledger.dailyRecords[snapshotDay] = row
                }
            } else {
                // Counter reset within the same day.
                ledger.priorDaysInput = 0
                ledger.priorDaysCached = 0
                ledger.priorDaysWrite = 0
                ledger.priorDaysOutput = 0
                ledger.dailyRecords[snapshotDay] = totals
            }
            ledger.lastInput = totals.inputTokens
            ledger.lastCached = totals.cachedInputTokens
            ledger.lastWrite = totals.cacheWriteInputTokens
            ledger.lastOutput = totals.outputTokens
            return ledger
        }

        if snapshotDay > ledger.lastDay {
            if newTotal >= prevTotal {
                ledger.priorDaysInput = ledger.lastInput
                ledger.priorDaysCached = ledger.lastCached
                ledger.priorDaysWrite = ledger.lastWrite
                ledger.priorDaysOutput = ledger.lastOutput
                let deltaInput = max(0, totals.inputTokens - ledger.priorDaysInput)
                let deltaCached = min(deltaInput, max(0, totals.cachedInputTokens - ledger.priorDaysCached))
                let deltaWrite = max(0, totals.cacheWriteInputTokens - ledger.priorDaysWrite)
                let deltaOutput = max(0, totals.outputTokens - ledger.priorDaysOutput)
                let deltaRow = ToolDailyUsage(
                    tool: "grok",
                    day: snapshotDay,
                    inputTokens: deltaInput,
                    cachedInputTokens: deltaCached,
                    cacheWriteInputTokens: deltaWrite,
                    outputTokens: deltaOutput
                )
                if deltaRow.totalTokens > 0 {
                    ledger.dailyRecords[snapshotDay] = deltaRow
                }
            } else {
                // New session counter replaced the file on a later day; keep prior days untouched.
                ledger.priorDaysInput = 0
                ledger.priorDaysCached = 0
                ledger.priorDaysWrite = 0
                ledger.priorDaysOutput = 0
                ledger.dailyRecords[snapshotDay] = totals
            }
            ledger.lastDay = snapshotDay
            ledger.lastInput = totals.inputTokens
            ledger.lastCached = totals.cachedInputTokens
            ledger.lastWrite = totals.cacheWriteInputTokens
            ledger.lastOutput = totals.outputTokens
            return ledger
        }

        // Out-of-order older timestamp; keep existing ledger without duplicating.
        return ledger
    }

    private func recordsFromGrokLedger(_ ledger: GrokUsageLedger, session: String) -> [String: ToolDailyUsage] {
        var out: [String: ToolDailyUsage] = [:]
        for (dayKey, row) in ledger.dailyRecords where row.totalTokens > 0 {
            let key = "grok:" + CodingCLITokenUsage.hash("usage-json-ledger:\(session):\(dayKey)")
            out[key] = row
        }
        return out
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
    private func parse(file: URL, root: URL, tool: String, cutoff: Date, now: Date) -> ParseFileResult {
        guard let h = try? FileHandle(forReadingFrom: file) else {
            return ParseFileResult(records: [:], failed: true, errorCode: "read_failed")
        }
        defer { try? h.close() }
        // Desktop logs can omit agentId. Mirrored copies retain the same relative session path.
        let relative = file.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        let fileID = tool == "kimi" ? CodingCLITokenUsage.hash(relative) : file.resolvingSymlinksInPath().path
        var pending = Data(), result: [String: ToolDailyUsage] = [:]
        var lineIndex = 0
        var nonEmptyLines = 0
        var validJSONLines = 0
        func read(_ line: Data) {
            lineIndex += 1
            guard let text = String(data: line, encoding: .utf8) else {
                nonEmptyLines += 1
                return
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            nonEmptyLines += 1
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
            validJSONLines += 1
            guard text.contains(tool == "muse" ? "model_completed" : "usage") else { return }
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
        while true {
            let chunk: Data?
            do {
                chunk = try h.read(upToCount: 65536)
            } catch {
                return ParseFileResult(records: [:], failed: true, errorCode: "read_failed")
            }
            guard let chunk, !chunk.isEmpty else { break }
            pending.append(chunk)
            while let n = pending.firstIndex(of: 10) { read(pending.subdata(in: pending.startIndex..<n)); pending.removeSubrange(pending.startIndex...n) }
        }
        // Do not parse an unfinished tail while the agent is writing it; however,
        // if the entire file had no newlines and contains invalid non-empty data, flag parse failure.
        if nonEmptyLines == 0 && !pending.isEmpty {
            let trimmed = String(data: pending, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "invalid"
            if !trimmed.isEmpty && (try? JSONSerialization.jsonObject(with: pending) as? [String: Any]) == nil {
                return ParseFileResult(records: [:], failed: true, errorCode: "parse_failed")
            }
        }
        if nonEmptyLines > 0 && validJSONLines < nonEmptyLines {
            return ParseFileResult(records: result, failed: true, errorCode: "parse_failed")
        }
        return ParseFileResult(records: result, failed: false, errorCode: nil)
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
