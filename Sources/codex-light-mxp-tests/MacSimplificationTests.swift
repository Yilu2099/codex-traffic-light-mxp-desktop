import Foundation
import CodexTrafficLightCore

func testCodexHealthCacheReusesResultBySizeAndMtime() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-health-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let codexHome = root.appendingPathComponent(".codex", isDirectory: true)
    let sessions = codexHome.appendingPathComponent("sessions/2026/12/25", isDirectory: true)
    let cacheURL = root.appendingPathComponent("codex-health-cache.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    let now = ISO8601DateFormatter().date(from: "2026-12-25T04:00:00Z")!
    let file = sessions.appendingPathComponent("rollout-2026-12-25T11-00-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl")
    let validContent = "{\"type\":\"session_meta\",\"payload\":{}}\n"
    try validContent.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: file.path)

    let first = CollectorHealthReport.buildCodexHealth(codexHome: codexHome, now: now, cacheURL: cacheURL)
    try expectEqual(first.filesFailed, 0, "initial valid codex session should pass health inspection")
    try expect(FileManager.default.fileExists(atPath: cacheURL.path), "codex health cache should be persisted")

    // Remove read permission without altering size/mtime: cache hit must still reuse healthy status
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
    let cached = CollectorHealthReport.buildCodexHealth(codexHome: codexHome, now: now, cacheURL: cacheURL)
    try expectEqual(cached.filesFailed, 0, "unchanged size+mtime should reuse cached codex health without re-reading disk")

    // Restore permission and mutate content/mtime to corrupt line: cache must invalidate and re-inspect
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    try (validContent + "{corrupt-line\n").write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    let invalidated = CollectorHealthReport.buildCodexHealth(codexHome: codexHome, now: now, cacheURL: cacheURL)
    try expectEqual(invalidated.filesFailed, 1, "modified codex session must invalidate cache and detect corrupt line")
    try expectEqual(invalidated.lastErrorCode, "parse_failed", "corrupt codex session reports allowlisted parse_failed")
}

func testClaudeStreamingPartialTailSkippedAndMixedCorruptCached() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-simplification-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let projects = root.appendingPathComponent("projects/p1", isDirectory: true)
    let cacheURL = root.appendingPathComponent("claude-cache.json")
    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)

    let stamp = ISO8601DateFormatter().string(from: Date())
    let valid1 = #"{"type":"assistant","timestamp":"\#(stamp)","message":{"id":"m-stream","usage":{"input_tokens":100,"cache_read_input_tokens":20,"cache_creation_input_tokens":0,"output_tokens":30}}}"#
    let streamingFile = projects.appendingPathComponent("streaming.jsonl")
    // Complete line followed by an unterminated partial streaming JSON line (no trailing newline)
    try (valid1 + "\n{\"type\":\"assistant\",\"message\":{\"id\":\"half\"").write(to: streamingFile, atomically: true, encoding: .utf8)

    let collector = ClaudeTokenUsageCollector()
    let streamResult = collector.collectWithStats(root: root.appendingPathComponent("projects"), days: 7, cacheURL: cacheURL)
    try expectEqual(streamResult.filesFailed, 0, "trailing unterminated streaming half-line must not mark Claude file as failed")
    try expectEqual(streamResult.filesParsed, 1, "streaming file with valid completed lines counts as parsed")
    try expectEqual(streamResult.rows.first?.totalTokens, 150, "completed streaming usage is collected accurately")

    // Historical file with an embedded corrupt line + valid line: cache parsed valid rows by signature
    let valid2 = #"{"type":"assistant","timestamp":"\#(stamp)","message":{"id":"m-mixed","usage":{"input_tokens":50,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":10}}}"#
    let mixedFile = projects.appendingPathComponent("mixed.jsonl")
    try (valid2 + "\n{broken-middle-line\n").write(to: mixedFile, atomically: true, encoding: .utf8)

    let firstMixed = collector.collectWithStats(root: root.appendingPathComponent("projects"), days: 7, cacheURL: cacheURL)
    try expectEqual(firstMixed.filesFailed, 1, "mixed-corrupt file reports failure count")
    try expectEqual(firstMixed.rows.first?.totalTokens, 210, "valid messages from both files are preserved")

    // Block reads on mixedFile without changing size/mtime to prove second run hits cache instead of re-reading
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: mixedFile.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: mixedFile.path) }
    let secondMixed = collector.collectWithStats(root: root.appendingPathComponent("projects"), days: 7, cacheURL: cacheURL)
    try expectEqual(secondMixed.filesFailed, 1, "cached mixed-corrupt file preserves failure count without re-reading disk")
    try expectEqual(secondMixed.lastErrorCode, "parse_failed", "cached mixed-corrupt file preserves allowlisted error code")
    try expectEqual(secondMixed.rows.first?.totalTokens, 210, "cached mixed-corrupt file preserves valid token total")
}

func testToolUsageMixedCorruptFileCachedBySignature() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tool-mixed-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let now = ISO8601DateFormatter().date(from: "2026-11-12T06:00:00Z")!

    let kimiFile = home.appendingPathComponent(".kimi/sessions/s1/wire.jsonl")
    try FileManager.default.createDirectory(at: kimiFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    let validKimi = #"{"timestamp":1794460000,"message":{"type":"StatusUpdate","payload":{"message_id":"k-cache","token_usage":{"input_other":40,"input_cache_read":10,"input_cache_creation":0,"output":20}}}}"#
    try (validKimi + "\n{corrupt-kimi-line\n").write(to: kimiFile, atomically: true, encoding: .utf8)

    let collector = ToolTokenUsageCollector()
    let first = collector.collectWithHealth(home: home, now: now, environment: [:])
    try expectEqual(first.rows.first(where: { $0.tool == "kimi" })?.totalTokens, 70, "first run preserves valid Kimi tokens")
    try expectEqual(first.health.tools["kimi"]?.filesFailed, 1, "first run records failed count for mixed-corrupt Kimi file")

    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: kimiFile.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: kimiFile.path) }
    let second = collector.collectWithHealth(home: home, now: now, environment: [:])
    try expectEqual(second.rows.first(where: { $0.tool == "kimi" })?.totalTokens, 70, "second run reuses cached valid Kimi tokens without re-reading file")
    try expectEqual(second.health.tools["kimi"]?.filesFailed, 1, "second run preserves failed count from cache")
    try expectEqual(second.health.tools["kimi"]?.lastErrorCode, "parse_failed", "second run preserves allowlisted parse_failed")
}

func testUpdateLedgerCapsAtSixHoursAndClassifiesPackageErrors() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("update-ledger-cap-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = UpdateLedger(url: root.appendingPathComponent("update-attempts.json"))
    let start = Date(timeIntervalSince1970: 1_790_000_000)

    for step in 0..<10 {
        ledger.recordFailure(version: "1.2.214", now: start.addingTimeInterval(Double(step) * 30_000))
    }
    let lastAttempt = start.addingTimeInterval(9 * 30_000)
    let waitAfter10m = ledger.waitBefore(retrying: "1.2.214", now: lastAttempt.addingTimeInterval(600))
    try expect(waitAfter10m != nil && waitAfter10m?.isInfinite == false, "repeated failures must never permanently abandon a version")
    try expectEqual(waitAfter10m, 21_000, "backoff caps at 6 hours (21600s)")
    try expect(ledger.waitBefore(retrying: "1.2.214", now: lastAttempt.addingTimeInterval(21_600)) == nil, "retry reopens every 6 hours")

    // Error classification: bad package triggers backoff, transient/network errors do not
    for badPkgCode in ["update_checksum_mismatch", "update_signature_invalid", "update_package_invalid"] {
        try expect(UpdateLedger.isPackageFailureCode(badPkgCode), "\(badPkgCode) must count as package failure")
    }
    for transientCode in ["update_download_failed", "update_manifest_invalid", "update_launch_failed", "update_command_failed", "update_url_-1001"] {
        try expect(!UpdateLedger.isPackageFailureCode(transientCode), "\(transientCode) is transient and must not trip package backoff")
    }
    try expect(!UpdateLedger.isPackageFailure(URLError(.timedOut)), "URLError timeout must not count as bad package")
}

func testGrindOutboxDoesNotFreezeWithoutV8AckAndAllowsFiveMinuteClockSkew() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-unfrozen-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
    let stateURL = root.appendingPathComponent("grind-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    func line(_ type: String, _ payload: [String: Any], at: String) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": at, "payload": payload])
        data.append(10)
        return data
    }
    let session1 = sessions.appendingPathComponent("rollout-s1.jsonl")
    var content1 = try line("session_meta", ["source": "vscode", "id": "s1"], at: "2026-10-14T16:00:00Z")
    content1.append(try line("event_msg", ["type": "task_started", "turn_id": "t1", "turn_attribution": ["turn_trigger": "composer"]], at: "2026-10-14T16:00:01Z"))
    content1.append(try line("response_item", ["type": "message", "role": "user", "id": "u1", "content": [["type": "input_text", "text": "hello"]]], at: "2026-10-14T16:00:05Z"))
    try content1.write(to: session1)

    let collector = CodexGrindHistoryCollector()
    let now = DotInputCollector.parse("2026-10-14T16:05:00Z")!
    let initial = collector.collectIncremental(codexHome: root.appendingPathComponent("codex"), now: now, stateURL: stateURL)
    try expect(initial.coverageComplete, "initial full replay establishes complete baseline")
    try expectEqual(initial.sessions.count, 1, "initial replay captures session 1")

    // Simulate server returning ok without interaction_v8 confirmation (no acknowledgeUploaded called)
    let unackedResult = try JSONDecoder().decode(
        TeamUsageSyncResult.self,
        from: Data(#"{"status":"ok","accepted":0,"total":0}"#.utf8)
    )
    try expect(!TeamUsageSyncService.shouldAcknowledgeGrindUpload(payloadMode: "interaction_v8", result: unackedResult), "missing v8 confirmation does not clear pending outbox")

    // New session arrives with timestamp +3 minutes ahead of local clock (within 5-minute tolerance)
    let session2 = sessions.appendingPathComponent("rollout-s2.jsonl")
    var content2 = try line("session_meta", ["source": "vscode", "id": "s2"], at: "2026-10-14T16:06:00Z")
    content2.append(try line("event_msg", ["type": "task_started", "turn_id": "t2", "turn_attribution": ["turn_trigger": "composer"]], at: "2026-10-14T16:06:01Z"))
    content2.append(try line("response_item", ["type": "message", "role": "user", "id": "u2", "content": [["type": "input_text", "text": "next"]]], at: "2026-10-14T16:08:00Z"))
    try content2.write(to: session2)

    let next = collector.collectIncremental(codexHome: root.appendingPathComponent("codex"), now: now, stateURL: stateURL)
    try expectEqual(next.sessions.count, 2, "unacknowledged v8 outbox must not freeze; new sessions continue scanning incrementally")
    try expect(next.sessions.contains(where: { $0.sessionId == "rollout-s2" || $0.sessionId == "s2" }), "new session within 5-minute future clock skew is accepted")
}

func testTodayCodexUsageRelaxesContextWindowAndComponentEquation() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("today-relaxed-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let sessions = root.appendingPathComponent("codex/sessions", isDirectory: true)
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)

    let file = sessions.appendingPathComponent("rollout-2026-08-26T05-00-00-77777777-7777-7777-7777-777777777777.jsonl")
    try "{\"type\":\"session_meta\",\"payload\":{}}\n".write(to: file, atomically: true, encoding: .utf8)
    let formatter = ISO8601DateFormatter()
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    _ = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T05:00:00Z")!)

    // Event 1: delta (500_000) exceeds model_context_window (200_000) -> must still count (no tight context_window cap)
    // Event 2: input + output (100 + 50 = 150) != total_tokens (200) -> gentle fallback counts 200 instead of dropping
    // Event 3: missing output_tokens with total_tokens = 300 -> gentle fallback counts 300 instead of dropping
    let rows = [
        #"{"type":"event_msg","timestamp":"2026-08-26T05:01:00.000Z","payload":{"type":"token_count","info":{"model_context_window":200000,"last_token_usage":{"input_tokens":450000,"output_tokens":50000,"total_tokens":500000},"total_token_usage":{"input_tokens":450000,"output_tokens":50000,"total_tokens":500000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T05:02:00.000Z","payload":{"type":"token_count","info":{"model_context_window":200000,"last_token_usage":{"input_tokens":100,"cache_write_input_tokens":50,"output_tokens":50,"total_tokens":200},"total_token_usage":{"input_tokens":450100,"cache_write_input_tokens":50,"output_tokens":50050,"total_tokens":500200}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T05:03:00.000Z","payload":{"type":"token_count","info":{"model_context_window":200000,"last_token_usage":{"input_tokens":250,"total_tokens":300},"total_token_usage":{"input_tokens":450350,"total_tokens":500500}}}}"#,
    ].joined(separator: "\n") + "\n"
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(rows.utf8))
    try handle.close()

    let report = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T05:04:00Z")!)
    try expectEqual(report.tokens, 500_500, "turns exceeding model_context_window or with mismatched/incomplete components should be accepted via gentle fallback")
    try expectEqual(report.pendingTokens, 0, "none of these valid turns should be quarantined")
    try expectEqual(report.anomalyCount, 0, "none of these valid turns should increment anomalyCount")
}

func testNativeUsageReceiptAccumulatesMultiStepTurnBeyond256() throws {
    func usage(_ input: Int, _ cached: Int, _ output: Int, _ reasoning: Int) -> [String: Any] {
        ["input_tokens": input, "cached_input_tokens": cached, "output_tokens": output,
         "reasoning_output_tokens": reasoning, "total_tokens": input + output]
    }
    func receipt(_ id: String, input: Int = 100, cached: Int = 40, output: Int = 20, reasoning: Int = 5) -> [String: Any] {
        ["response_id": id, "turn_id": "turn-multi", "thread_id": "thread-1",
         "usage": usage(input, cached, output, reasoning)]
    }

    var state = NativeUsageReceipt()
    _ = state.consume(current: usage(1000, 400, 200, 50))
    state.startTurn("turn-multi")

    // Observe two distinct receipts in the same turn before one token_count arrives
    state.observe(receipt("resp-a", input: 100, cached: 40, output: 20, reasoning: 5), canonicalThreadID: "thread-1")
    state.observe(receipt("resp-b", input: 150, cached: 50, output: 30, reasoning: 10), canonicalThreadID: "thread-1")
    try expect(
        state.consume(current: usage(1250, 490, 250, 65), expectedDelta: 300),
        "multiple distinct receipts in one turn should accumulate and certify the combined delta"
    )

    // Verify 300 sequential steps in one turn all certify without hitting any 256-step hard limit
    var curIn = 1250, curCached = 490, curOut = 250, curReason = 65
    for step in 1...300 {
        state.observe(receipt("step-\(step)"), canonicalThreadID: "thread-1")
        curIn += 100; curCached += 40; curOut += 20; curReason += 5
        try expect(
            state.consume(current: usage(curIn, curCached, curOut, curReason), expectedDelta: 120),
            "step \(step) beyond 256 must still certify cleanly"
        )
    }
    let encoded = try JSONEncoder().encode(state)
    try expect(encoded.count < 10_000, "sliding window keeps persisted receipt state bounded")
}

func testCursorUsageCacheMergesIncrementallyByDayAndTool() throws {
    let existing: [ToolDailyUsage] = [
        ToolDailyUsage(tool: "cursor", day: "2026-12-20", inputTokens: 1000, cachedInputTokens: 200, cacheWriteInputTokens: 0, outputTokens: 300),
        ToolDailyUsage(tool: "cursor", day: "2026-12-24", inputTokens: 5000, cachedInputTokens: 1000, cacheWriteInputTokens: 0, outputTokens: 1000),
        ToolDailyUsage(tool: "deepseek", day: "2026-12-24", inputTokens: 2000, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 500),
        ToolDailyUsage(tool: "cursor", day: "2025-11-01", inputTokens: 999, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 1),
    ]
    // Page 1 (500 events) only covers 2026-12-24 (truncated lower) and 2026-12-25 (new day)
    let incoming: [ToolDailyUsage] = [
        ToolDailyUsage(tool: "cursor", day: "2026-12-24", inputTokens: 1200, cachedInputTokens: 200, cacheWriteInputTokens: 0, outputTokens: 300),
        ToolDailyUsage(tool: "cursor", day: "2026-12-25", inputTokens: 3000, cachedInputTokens: 500, cacheWriteInputTokens: 0, outputTokens: 800),
        ToolDailyUsage(tool: "deepseek", day: "2026-12-24", inputTokens: 3500, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 700),
    ]
    let merged = ExtraToolTokenUsageCollector.mergeCursorDailyRows(
        existing: existing,
        incoming: incoming,
        cutoffDay: "2025-12-25"
    )
    let byKey = Dictionary(uniqueKeysWithValues: merged.map { ("\($0.day)|\($0.tool)", $0.totalTokens) })
    try expectEqual(byKey["2026-12-20|cursor"], 1300, "earlier history day must be preserved when page 1 omits it")
    try expectEqual(byKey["2026-12-24|cursor"], 6000, "truncated page-1 day must not overwrite a larger persisted daily total")
    try expectEqual(byKey["2026-12-24|deepseek"], 4200, "growing day|tool total must update to the newer higher value")
    try expectEqual(byKey["2026-12-25|cursor"], 3800, "new day from page 1 is added")
    try expectEqual(byKey["2025-11-01|cursor"], nil, "rows older than cutoffDay are pruned")
}
