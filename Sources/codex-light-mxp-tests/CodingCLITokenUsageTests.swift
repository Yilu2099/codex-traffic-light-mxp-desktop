import Foundation
import SQLite3
import CodexTrafficLightCore

func testGeminiAndGrokTokenCollection() throws {
    let now = ISO8601DateFormatter().date(from: "2026-11-12T00:00:00Z")!
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("coding-cli-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }

    func write(_ path: String, _ text: String) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    let modelMessage = #"{"type":"gemini","id":"private-message-id","timestamp":"2026-11-10T15:59:59.999Z","tokens":{"input":40,"cached":25,"tool":5,"output":9,"thoughts":6,"total":60},"content":"PRIVATE_ASSISTANT_TEXT"}"#
    let amended = modelMessage.replacingOccurrences(of: #""output":9"#, with: #""output":8"#)
        .replacingOccurrences(of: #""total":60"#, with: #""total":59"#)
    let header = #"{"sessionId":"private-session-id"}"#
    let nextDay = #"{"type":"gemini","id":"second","timestamp":"2026-11-10T16:00:00Z","tokens":{"input":8,"cached":20,"output":2,"total":30}}"#
    let malformed = #"{"type":"gemini","id":"invalid","timestamp":"2026-11-10T16:00:00Z","tokens":{"input":8,"cached":20,"output":2,"total":10}}"#
    let userMessage = #"{"type":"user","id":"user","timestamp":"2026-11-10T16:00:00Z","tokens":{"input":999},"content":"PRIVATE_USER_TEXT"}"#
    try write(".gemini/tmp/project/chats/main.json", #"{"sessionId":"private-session-id","messages":["# + modelMessage + "]}")
    let migrated = [header, modelMessage, #"{"$set":{"messages":["# + amended + "]}}", nextDay, malformed, userMessage].joined(separator: "\n") + "\n"
    try write(".gemini/tmp/project/chats/main.jsonl", migrated)
    try write(".cache/.gemini/tmp/project/chats/copy.jsonl", migrated)
    try write(".gemini/tmp/project/other/main.jsonl", migrated.replacingOccurrences(of: "private-session-id", with: "outside-chat"))

    let grok = #"{"timestamp":1794326399,"params":{"sessionId":"private-grok-session","_meta":{"eventId":"private-event-id","agentTimestampMs":1794326400123},"update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":40,"outputTokens":10,"totalTokens":50,"modelUsage":{"grok-one":{"inputTokens":30,"cachedReadTokens":20,"cacheCreationTokens":3,"outputTokens":7,"reasoningTokens":4,"totalTokens":37},"grok-two":{"inputTokens":10,"cachedReadTokens":5,"outputTokens":3,"totalTokens":13}}},"text":"PRIVATE_GROK_TEXT"}}}"#
    let older = #"{"timestamp":1794326399,"params":{"sessionId":"private-grok-session","update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":8,"cachedReadTokens":3,"outputTokens":5,"reasoningTokens":2}}}}"#
    let partial = grok.replacingOccurrences(of: "private-event-id", with: "partial-event")
    let contextOnly = grok.replacingOccurrences(of: "turn_completed", with: "usage_update")
        .replacingOccurrences(of: "private-event-id", with: "context-usage")
    let turns = [grok, older, contextOnly].joined(separator: "\n") + "\n"
    try write(".grok/sessions/project/session/updates.jsonl", turns + partial)
    try write(".grok/sessions/copy/session/updates.jsonl", turns)
    try write(".grok/sessions/project/session/signals.json", #"{"contextTokensUsed":1000000}"#)

    let collector = ToolTokenUsageCollector()
    let rows = collector.collect(home: home, now: now, environment: [:])
    let expected = [
        ToolDailyUsage(tool: "gemini", day: "2026-11-10", inputTokens: 45, cachedInputTokens: 25, cacheWriteInputTokens: 0, outputTokens: 14),
        ToolDailyUsage(tool: "grok", day: "2026-11-10", inputTokens: 8, cachedInputTokens: 3, cacheWriteInputTokens: 0, outputTokens: 5),
        ToolDailyUsage(tool: "gemini", day: "2026-11-11", inputTokens: 28, cachedInputTokens: 20, cacheWriteInputTokens: 0, outputTokens: 2),
        ToolDailyUsage(tool: "grok", day: "2026-11-11", inputTokens: 37, cachedInputTokens: 25, cacheWriteInputTokens: 3, outputTokens: 10),
    ]
    try expectEqual(rows, expected, "Gemini and Grok completed usage reconciles and copied logs count once at UTC+8 midnight")
    try expectEqual(collector.collect(home: home, now: now, environment: [:]), rows, "metadata cache remains idempotent")

    try write("alternate-home/.gemini/tmp/project/chats/older.json",
              #"{"sessionId":"legacy-only","messages":["# + malformed.replacingOccurrences(of: #""input":8"#, with: #""input":"invalid""#)
                + "," + modelMessage + "]}")
    try write("alternate-grok/sessions/project/session/updates.jsonl", older + "\n")
    let overrides = ["GEMINI_CLI_HOME": home.appendingPathComponent("alternate-home").path,
                     "GROK_HOME": home.appendingPathComponent("alternate-grok").path]
    let selected = collector.collect(home: home, now: now, environment: overrides)
    try expectEqual(selected.map(\.totalTokens), [60, 13],
                    "tool home overrides select only configured roots and valid legacy messages")

    let encoded = String(data: try JSONEncoder().encode(rows), encoding: .utf8)!
    let cache = try String(contentsOf: home.appendingPathComponent(".wanhe-codex-token/tool-usage-cache.json"), encoding: .utf8)
    for privateValue in ["PRIVATE_", "private-session-id", "private-message-id", "private-grok-session", "private-event-id", home.path] {
        try expect(!encoded.contains(privateValue) && !cache.contains(privateValue), "text and raw session metadata are omitted")
    }
}

func testGrokRelaxedFallbackAndCollectorHealth() throws {
    let now = ISO8601DateFormatter().date(from: "2026-11-12T06:00:00Z")!
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("collector-health-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }

    func write(_ path: String, _ text: String) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    // 1. Grok relaxed validation: totalTokens off by a few tokens, cached+write > input, reasoning > output
    let relaxedLine = #"{"timestamp":1794460000,"params":{"sessionId":"s-relaxed","_meta":{"eventId":"ev-relaxed"},"update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":100,"cachedReadTokens":80,"cacheCreationTokens":40,"outputTokens":10,"reasoningTokens":15,"totalTokens":123}}}}"#
    try write(".grok/sessions/p1/s1/updates.jsonl", relaxedLine + "\n")

    // 2. Grok usage.json fallback when updates.jsonl has no turn_completed
    try write(".grok/sessions/p1/s2/updates.jsonl", #"{"timestamp":1794460000,"params":{"update":{"sessionUpdate":"usage_update"}}}"# + "\n")
    try write(".grok/sessions/p1/s2/usage.json", #"{"sessionId":"s2","updatedAt":"2026-11-12T05:00:00Z","usage":{"inputTokens":200,"cachedReadTokens":50,"outputTokens":40,"totalTokens":245}}"#)

    // 3. ~/.grokbot directory support via usage.json
    try write(".grokbot/sessions/bot1/usage.json", #"{"updatedAt":"2026-11-12T04:00:00Z","inputTokens":30,"outputTokens":20}"#)

    // 4. Zouzhe statev2.sqlite Grok session support (on another day so it merges cleanly)
    let zouzheDB = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite")
    try FileManager.default.createDirectory(at: zouzheDB.deletingLastPathComponent(), withIntermediateDirectories: true)
    var db: OpaquePointer?
    try expectEqual(sqlite3_open(zouzheDB.path, &db), SQLITE_OK, "create test statev2.sqlite")
    defer { if let db { sqlite3_close(db) } }
    let createSQL = """
    CREATE TABLE orchestration_v2_projection_provider_turns (
        provider_turn_id TEXT,
        status TEXT,
        completed_at TEXT,
        started_at TEXT,
        payload_json TEXT
    );
    INSERT INTO orchestration_v2_projection_provider_turns VALUES (
        'grok:turn:1',
        'completed',
        '2026-11-10T04:00:00Z',
        '2026-11-10T03:59:00Z',
        '{"turnTokenUsage":{"usageStatus":"complete","inputTokens":500,"cachedInputTokens":100,"cacheCreationTokens":20,"outputTokens":80}}'
    );
    """
    try expectEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK, "seed test statev2.sqlite")

    // 5. Antigravity directory with only .pb files (proto_zero) + active quota => quotaMismatch = true & status = warn
    try write(".gemini/antigravity-cli/conversations/sample-a.pb", "pb-bytes")
    try write(".gemini/antigravity-cli/conversations/sample-b.pb", "pb-bytes")

    let memberships: [String: ToolMembership] = [
        "antigravity": ToolMembership(
            plan: "pro",
            windows: [ToolMembership.Window(key: "seven_day", usedPercent: 35.2, resetsAt: nil)],
            quotaObservedAt: "2026-11-12T06:00:00Z"
        )
    ]

    let result = ToolTokenUsageCollector().collectWithHealth(
        home: home,
        now: now,
        environment: [:],
        memberships: memberships,
        manual: true
    )

    let grokRows = result.rows.filter { $0.tool == "grok" }
    try expectEqual(grokRows.count, 2, "grok rows include local relaxed+fallback+grokbot on today and zouzhe on 2026-11-10")
    let nov10Grok = grokRows.first { $0.day == "2026-11-10" }
    try expectEqual(nov10Grok?.totalTokens, 580, "zouzhe grok session is collected")
    let nov12Grok = grokRows.first { $0.day == "2026-11-12" }
    // s1: input 100 (write 40, non-write 60, cached clamped 60), output 15 => total 115
    // s2: input 200, output 40 => total 240
    // bot1: input 30, output 20 => total 50
    try expectEqual(nov12Grok?.totalTokens, 405, "relaxed grok + usage.json fallback + grokbot sum accurately")

    try expectEqual(result.health.manual, true, "manual flag propagated to collectorHealth")
    guard let ag = result.health.tools["antigravity"] else {
        try expect(false, "antigravity health exists")
        return
    }
    try expectEqual(ag.dirFound, true, "antigravity dirFound recorded")
    try expectEqual(ag.extCounts["pb"], 2, "antigravity pb extension count recorded")
    try expectEqual(ag.quotaUsedPct, 35.2, "antigravity quotaUsedPct recorded")
    try expectEqual(ag.quotaMismatch, true, "quotaMismatch flagged when quota used > 0 and recent7dTokens == 0")
    try expectEqual(ag.status, "warn", "antigravity status is warn on quotaMismatch/proto_zero")
    try expectEqual(ag.lastErrorCode, "proto_zero", "antigravity reports proto_zero when only pb files exist")

    // Verify collectorHealth JSON is lightweight (<2KB) and contains no paths or secrets
    let healthData = try JSONEncoder().encode(result.health)
    let healthJSON = String(data: healthData, encoding: .utf8)!
    try expect(healthData.count < 2048, "collectorHealth JSON stays under 2KB")
    try expect(!healthJSON.contains(home.path) && !healthJSON.contains("sample-a"), "collectorHealth omits file paths and names")
}

func testCollectorHealthSanitizationAndThreshold() throws {
    // 1. Arbitrary raw error text / path / username / credential must never leak
    let leaky = CollectorHealthReport.evaluateTool(
        dirFound: true,
        extCounts: ["jsonl": 1],
        filesMatched: 1,
        filesParsed: 0,
        filesFailed: 1,
        todayTokens: 0,
        recent7dTokens: 0,
        quotaUsedPct: nil,
        lastErrorCode: "/Users/alice/secret Bearer sk-live-1234567890",
        lastErrorSummary: "failed reading /Users/alice/.grok with token=ghp_abcdefghij123456"
    )
    try expectEqual(leaky.lastErrorCode, "unknown_error", "unknown raw error code collapses to fixed code")
    try expectEqual(leaky.lastErrorSummary, "采集异常", "summary comes only from fixed safe table")
    let encoded = String(data: try JSONEncoder().encode(leaky), encoding: .utf8)!
    for forbidden in ["/Users/alice", "alice", "sk-live", "ghp_", "Bearer"] {
        try expect(!encoded.contains(forbidden), "sanitized health omits \(forbidden)")
    }

    // 2. Sync error code helper strips server message / paths / credentials
    let rejected = TeamUsageSyncError.serverRejected(status: 502, message: "Bearer sk-secret /Users/bob")
    try expectEqual(CollectorHealthReport.sanitizedSyncErrorCode(for: rejected), "sync_http_502", "serverRejected logs only status code")
    let urlErr = URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://example.com/?token=sk-secret"])
    try expectEqual(CollectorHealthReport.sanitizedSyncErrorCode(for: urlErr), "sync_url_\(URLError.timedOut.rawValue)", "URLError logs only numeric code")

    // 3. dir_missing without effective quota usage (<5%) stays status = empty
    let missingNoQuota = CollectorHealthReport.evaluateTool(
        dirFound: false, extCounts: [:], filesMatched: 0, filesParsed: 0, filesFailed: 0,
        todayTokens: 0, recent7dTokens: 0, quotaUsedPct: nil
    )
    try expectEqual(missingNoQuota.lastErrorCode, "dir_missing", "missing dir records dir_missing")
    try expectEqual(missingNoQuota.status, "empty", "missing dir without quota stays empty")
    try expectEqual(missingNoQuota.quotaMismatch, false, "no quota means no mismatch")

    let missingLowQuota = CollectorHealthReport.evaluateTool(
        dirFound: false, extCounts: [:], filesMatched: 0, filesParsed: 0, filesFailed: 0,
        todayTokens: 0, recent7dTokens: 0, quotaUsedPct: 4.9
    )
    try expectEqual(missingLowQuota.status, "empty", "missing dir with <5% quota stays empty")
    try expectEqual(missingLowQuota.quotaMismatch, false, "quotaMismatch threshold is >= 5%")

    let missingHighQuota = CollectorHealthReport.evaluateTool(
        dirFound: false, extCounts: [:], filesMatched: 0, filesParsed: 0, filesFailed: 0,
        todayTokens: 0, recent7dTokens: 0, quotaUsedPct: 5.0
    )
    try expectEqual(missingHighQuota.quotaMismatch, true, "quota >= 5% with zero recent7dTokens flags mismatch")
    try expectEqual(missingHighQuota.status, "warn", "mismatch upgrades status to warn")
}

func testMultiToolFailureCountingAndNoFailedCache() throws {
    let now = ISO8601DateFormatter().date(from: "2026-11-12T06:00:00Z")!
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("multi-fail-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }

    func write(_ path: String, _ text: String) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    // Broken files across kimi, grok, gemini, antigravity, and claude (1 good + 1 broken)
    try write(".kimi/sessions/s1/wire.jsonl", "not-valid-json\n")
    try write(".grok/sessions/p1/s1/updates.jsonl", "{broken-json\n")
    try write(".grok/sessions/p1/s2/usage.json", "{broken-usage-json")
    try write(".gemini/tmp/proj/chats/bad.json", "{not-json")
    try write(".gemini/antigravity-cli/conversations/corrupt.db", "not-a-sqlite-file")
    try write(".claude/projects/p1/bad.jsonl", "{not-json\n")
    let validClaude = #"{"type":"assistant","timestamp":"2026-11-12T05:00:00Z","message":{"id":"msg-1","usage":{"input_tokens":100,"cache_read_input_tokens":20,"cache_creation_input_tokens":5,"output_tokens":30}}}"#
    try write(".claude/projects/p1/good.jsonl", validClaude + "\n")

    let collector = ToolTokenUsageCollector()
    let first = collector.collectWithHealth(home: home, now: now, environment: [:])

    let kimi = try expectUnwrap(first.health.tools["kimi"], "kimi health present")
    try expectEqual(kimi.filesMatched, 1, "kimi matched 1 file")
    try expectEqual(kimi.filesParsed, 0, "kimi parsed 0 files")
    try expectEqual(kimi.filesFailed, 1, "kimi failed 1 file")
    try expectEqual(kimi.lastErrorCode, "parse_failed", "kimi reports server-allowlisted parse_failed")

    let grok = try expectUnwrap(first.health.tools["grok"], "grok health present")
    try expectEqual(grok.filesMatched, 2, "grok matched updates.jsonl + usage.json")
    try expectEqual(grok.filesParsed, 0, "grok parsed 0 files")
    try expectEqual(grok.filesFailed, 2, "grok failed 2 files")
    try expectEqual(grok.lastErrorCode, "parse_failed", "grok reports server-allowlisted parse_failed")

    let gemini = try expectUnwrap(first.health.tools["gemini"], "gemini health present")
    try expectEqual(gemini.filesMatched, 1, "gemini matched 1 file")
    try expectEqual(gemini.filesParsed, 0, "gemini parsed 0 files")
    try expectEqual(gemini.filesFailed, 1, "gemini failed 1 file")
    try expectEqual(gemini.lastErrorCode, "parse_failed", "gemini reports server-allowlisted parse_failed")

    let ag = try expectUnwrap(first.health.tools["antigravity"], "antigravity health present")
    try expectEqual(ag.filesMatched, 1, "antigravity matched 1 db")
    try expectEqual(ag.filesParsed, 0, "antigravity parsed 0 dbs")
    try expectEqual(ag.filesFailed, 1, "antigravity failed 1 corrupt db")
    try expectEqual(ag.lastErrorCode, "db_locked", "antigravity reports fixed error code on corrupt db")

    let claude = try expectUnwrap(first.health.tools["claude"], "claude health present")
    try expectEqual(claude.filesMatched, 2, "claude reports real filesMatched=2")
    try expectEqual(claude.filesParsed, 1, "claude reports real filesParsed=1")
    try expectEqual(claude.filesFailed, 1, "claude reports real filesFailed=1")
    try expectEqual(claude.lastErrorCode, "parse_failed", "claude reports server-allowlisted parse_failed")

    // Verify failed empty entries were NOT written into cache
    let toolCacheURL = home.appendingPathComponent(".wanhe-codex-token/tool-usage-cache.json")
    let toolCacheData = try Data(contentsOf: toolCacheURL)
    let toolCacheObj = try JSONSerialization.jsonObject(with: toolCacheData) as? [String: Any]
    try expectEqual(toolCacheObj?.count ?? -1, 0, "failed files are not cached as successful entries")

    // Repair kimi wire.jsonl and verify re-scan succeeds without stale failure cache
    let validKimi = #"{"timestamp":1794460000,"message":{"type":"StatusUpdate","payload":{"message_id":"k1","token_usage":{"input_other":40,"input_cache_read":10,"input_cache_creation":0,"output":20}}}}"#
    try write(".kimi/sessions/s1/wire.jsonl", validKimi + "\n")
    let second = collector.collectWithHealth(home: home, now: now, environment: [:])
    let kimiAfter = try expectUnwrap(second.health.tools["kimi"], "kimi health present after repair")
    try expectEqual(kimiAfter.filesFailed, 0, "kimi recovers after repair")
    try expectEqual(kimiAfter.filesParsed, 1, "kimi parses repaired file")
    try expectEqual(kimiAfter.todayTokens, 70, "kimi counts tokens after repair")
}

func testGrokCrossDayIncrementalAndZouzheAdditiveWithLockFallback() throws {
    let day1Now = ISO8601DateFormatter().date(from: "2026-11-11T06:00:00Z")!
    let day2Now = ISO8601DateFormatter().date(from: "2026-11-12T06:00:00Z")!
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("grok-ledger-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }

    func write(_ path: String, _ text: String) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    let collector = ToolTokenUsageCollector()

    // 1. Cumulative usage.json on Day 1: 200 input + 40 output = 240
    try write(".grok/sessions/p1/s-cum/usage.json", #"{"sessionId":"s-cum","updatedAt":"2026-11-11T05:00:00Z","usage":{"inputTokens":200,"cachedReadTokens":50,"outputTokens":40}}"#)
    let r1 = collector.collect(home: home, now: day1Now, environment: [:])
    let r1Day1 = r1.first { $0.tool == "grok" && $0.day == "2026-11-11" }
    try expectEqual(r1Day1?.totalTokens, 240, "day 1 cumulative usage.json records initial total")

    // 2. Same cumulative usage.json grows on Day 2 to 350 input + 90 output = 440 total (+200 delta)
    try write(".grok/sessions/p1/s-cum/usage.json", #"{"sessionId":"s-cum","updatedAt":"2026-11-12T05:00:00Z","usage":{"inputTokens":350,"cachedReadTokens":80,"outputTokens":90}}"#)
    let r2 = collector.collect(home: home, now: day2Now, environment: [:])
    let r2Day1 = r2.first { $0.tool == "grok" && $0.day == "2026-11-11" }
    let r2Day2 = r2.first { $0.tool == "grok" && $0.day == "2026-11-12" }
    try expectEqual(r2Day1?.totalTokens, 240, "day 1 total preserved on cross-day update")
    try expectEqual(r2Day2?.totalTokens, 200, "day 2 records only cross-day delta without double counting")

    // 3. Per-turn dated usage.json assigns each turn to its own day
    let perTurnJSON = """
    {
      "sessionId": "s-turns",
      "updatedAt": "2026-11-12T05:00:00Z",
      "turns": [
        {"id": "t1", "updatedAt": "2026-11-10T04:00:00Z", "inputTokens": 60, "outputTokens": 15},
        {"id": "t2", "updatedAt": "2026-11-11T04:00:00Z", "inputTokens": 40, "outputTokens": 10}
      ]
    }
    """
    try write(".grok/sessions/p1/s-turns/usage.json", perTurnJSON)

    // 4. Add Grok Bot usage + Zouzhe independent Grok session on the SAME day (2026-11-12)
    try write(".grokbot/sessions/bot1/usage.json", #"{"updatedAt":"2026-11-12T04:00:00Z","inputTokens":30,"outputTokens":20}"#)

    let zouzheDB = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite")
    try FileManager.default.createDirectory(at: zouzheDB.deletingLastPathComponent(), withIntermediateDirectories: true)
    var db: OpaquePointer?
    try expectEqual(sqlite3_open(zouzheDB.path, &db), SQLITE_OK, "create zouzhe db")
    defer { if let db { sqlite3_close(db) } }
    let sql = """
    CREATE TABLE orchestration_v2_projection_provider_turns (
        provider_turn_id TEXT,
        status TEXT,
        completed_at TEXT,
        started_at TEXT,
        payload_json TEXT
    );
    INSERT INTO orchestration_v2_projection_provider_turns VALUES (
        'grok:turn:same-day',
        'completed',
        '2026-11-12T04:30:00Z',
        '2026-11-12T04:29:00Z',
        '{"turnTokenUsage":{"usageStatus":"complete","inputTokens":500,"cachedInputTokens":100,"cacheCreationTokens":20,"outputTokens":80}}'
    );
    """
    try expectEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, "seed zouzhe grok turn")

    let r3 = collector.collect(home: home, now: day2Now, environment: [:])
    let r3Day0 = r3.first { $0.tool == "grok" && $0.day == "2026-11-10" }
    let r3Day1 = r3.first { $0.tool == "grok" && $0.day == "2026-11-11" }
    let r3Day2 = r3.first { $0.tool == "grok" && $0.day == "2026-11-12" }
    try expectEqual(r3Day0?.totalTokens, 75, "per-turn usage.json credits 2026-11-10 turn")
    try expectEqual(r3Day1?.totalTokens, 290, "2026-11-11 combines cumulative day1 (240) + per-turn (50)")
    // 2026-11-12: local cumulative delta (200) + grokbot (50) + zouzhe independent grok (580) = 830
    try expectEqual(r3Day2?.totalTokens, 830, "local grok, grokbot, and zouzhe grok add instead of taking max")

    // 5. ZouzheTokenUsage.collectGrok uses signature cache and preserves last good result when SQLite is locked
    let zouzheCollector = ZouzheTokenUsageCollector()
    let cachedOK = zouzheCollector.collectGrok(home: home, now: day2Now)
    try expectEqual(cachedOK.first?.totalTokens, 580, "zouzhe collectGrok succeeds and populates cache")

    // Hold an exclusive lock on the database and advance `now` to next day to bypass signature match
    var lockDB: OpaquePointer?
    try expectEqual(sqlite3_open(zouzheDB.path, &lockDB), SQLITE_OK, "open locking connection")
    defer {
        if let lockDB {
            _ = sqlite3_exec(lockDB, "ROLLBACK", nil, nil, nil)
            sqlite3_close(lockDB)
        }
    }
    try expectEqual(sqlite3_exec(lockDB, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK, "acquire exclusive lock")
    let day3Now = ISO8601DateFormatter().date(from: "2026-11-13T06:00:00Z")!
    let fallbackRows = zouzheCollector.collectGrok(home: home, now: day3Now, busyTimeoutMs: 20)
    try expectEqual(fallbackRows.first?.totalTokens, 580, "zouzhe collectGrok preserves cached rows on SQLITE_BUSY instead of dropping to zero")
}

func testCodexLocalHealthIncludedInCollectorHealth() throws {
    let now = ISO8601DateFormatter().date(from: "2026-11-12T06:00:00Z")!
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-health-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }

    // 1. Missing .codex/sessions => status = empty, lastErrorCode = dir_missing
    let emptyResult = ToolTokenUsageCollector().collectWithHealth(home: home, now: now, environment: [:])
    let emptyCodex = try expectUnwrap(emptyResult.health.tools["codex"], "codex key always present in collectorHealth.tools")
    try expectEqual(emptyCodex.dirFound, false, "missing codex dirFound is false")
    try expectEqual(emptyCodex.status, "empty", "missing codex dir without quota stays empty")
    try expectEqual(emptyCodex.lastErrorCode, "dir_missing", "missing codex dir reports dir_missing")

    // 2. Populated .codex/sessions with today + official 7d buckets + quota
    let sessionFile = home.appendingPathComponent(".codex/sessions/2026/11/12/rollout-abc.jsonl")
    try FileManager.default.createDirectory(at: sessionFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "{}\n".write(to: sessionFile, atomically: true, encoding: .utf8)

    let codexHome = home.appendingPathComponent(".codex", isDirectory: true)
    let todayUsage = TodayLiveUsageReport(
        day: "2026-11-12",
        tokens: 1200,
        utcDay: "2026-11-12",
        utcTokens: 1200,
        updatedAt: "2026-11-12T06:00:00Z",
        source: "test"
    )
    let official = OfficialCodexUsageReport(
        lifetimeTokens: 50000,
        peakDailyTokens: 5000,
        dailyUsageBuckets: [
            OfficialDailyUsageBucket(startDate: "2026-11-10", tokens: 3000),
            OfficialDailyUsageBucket(startDate: "2026-11-12", tokens: 800),
            OfficialDailyUsageBucket(startDate: "2026-10-01", tokens: 9999)
        ],
        updatedAt: "2026-11-12T06:00:00Z"
    )
    let quota = TeamQuotaReport(
        weeklyRemainingPercent: 60,
        fiveHourRemainingPercent: 80,
        updatedAt: now,
        source: "test",
        planType: "pro"
    )
    let codexHealth = CollectorHealthReport.buildCodexHealth(
        codexHome: codexHome,
        todayLiveUsage: todayUsage,
        officialUsage: official,
        quota: quota,
        now: now
    )
    let populated = ToolTokenUsageCollector().collectWithHealth(
        home: home,
        now: now,
        environment: [:],
        codexHealth: codexHealth
    )
    let reportedCodex = try expectUnwrap(populated.health.tools["codex"], "codex health reported")
    try expectEqual(reportedCodex.status, "ok", "codex status is ok when files and tokens exist")
    try expectEqual(reportedCodex.dirFound, true, "codex dirFound is true")
    try expectEqual(reportedCodex.extCounts["jsonl"], 1, "codex counts jsonl extension")
    try expectEqual(reportedCodex.filesMatched, 1, "codex filesMatched=1")
    try expectEqual(reportedCodex.filesParsed, 1, "codex filesParsed=1")
    try expectEqual(reportedCodex.filesFailed, 0, "codex filesFailed=0")
    try expectEqual(reportedCodex.todayTokens, 1200, "codex todayTokens=1200")
    try expectEqual(reportedCodex.recent7dTokens, 4200, "codex recent7dTokens sums 3000 + max(800, 1200)")
    try expectEqual(reportedCodex.quotaUsedPct, 40.0, "codex quotaUsedPct picks max window usage")
    try expectEqual(reportedCodex.quotaMismatch, false, "codex has no quotaMismatch when recent7dTokens > 0")
}

private func expectUnwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else {
        try expect(false, message)
        fatalError("unreachable")
    }
    return value
}

func testClientUpdateErrorSanitizerStripsPathsAndCredentials() throws {
    struct MockSafeError: ClientUpdateSafeError {
        let safeUpdateErrorCode: String
    }

    // 1. Safe errors and known fixed codes pass through cleanly
    try expectEqual(
        ClientUpdateErrorSanitizer.sanitize(error: MockSafeError(safeUpdateErrorCode: "update_checksum_mismatch")),
        "update_checksum_mismatch",
        "known safe update error code is preserved"
    )
    try expectEqual(
        ClientUpdateErrorSanitizer.sanitize(rawMessage: "launch_agent_bridge_failed"),
        "launch_agent_bridge_failed",
        "bridge failure code is preserved"
    )
    try expectEqual(
        ClientUpdateErrorSanitizer.sanitize(rawMessage: nil),
        "",
        "nil error sanitizes to empty string"
    )

    // 2. NSError containing a macOS username with spaces and credentials never leaks
    let cocoaErr = NSError(
        domain: NSCocoaErrorDomain,
        code: NSFileWriteNoPermissionError,
        userInfo: [
            NSFilePathErrorKey: "/Users/Alice Smith/.wanhe-codex-token/app/staging-123/update.tar.gz",
            NSLocalizedDescriptionKey: "Cannot write /Users/Alice Smith/secret Bearer sk-live-9876543210"
        ]
    )
    let sanitizedCocoa = ClientUpdateErrorSanitizer.sanitize(error: cocoaErr)
    try expectEqual(sanitizedCocoa, "update_cocoa_\(NSFileWriteNoPermissionError)", "Cocoa NSError collapses to numeric code")
    for forbidden in ["Alice", "Smith", "/Users", "sk-live", "Bearer", "staging"] {
        try expect(!sanitizedCocoa.contains(forbidden), "sanitized Cocoa error omits \(forbidden)")
    }

    // 3. URLError containing query token never leaks
    let urlErr = URLError(.cannotConnectToHost, userInfo: [
        NSURLErrorFailingURLStringErrorKey: "https://example.com/update?token=ghp_secret123456"
    ])
    let sanitizedURL = ClientUpdateErrorSanitizer.sanitize(error: urlErr)
    try expectEqual(sanitizedURL, "update_url_\(URLError.cannotConnectToHost.rawValue)", "URLError collapses to numeric code")
    try expect(!sanitizedURL.contains("ghp_") && !sanitizedURL.contains("example.com"), "sanitized URLError omits URL and token")

    // 4. Raw system/tar/path strings (including spaces in username) always collapse to update_failed
    let rawLeak = "command failed: tar: Error opening archive: Failed to open '/Users/Bob Jones/.wanhe-codex-token/app/staging/update.tar.gz' token=eyJhbGciOiJIUzI1NiJ9.abc.def"
    let sanitizedRaw = ClientUpdateErrorSanitizer.sanitize(rawMessage: rawLeak)
    try expectEqual(sanitizedRaw, "update_failed", "raw error text collapses to fixed update_failed code")
    for forbidden in ["Bob", "Jones", "/Users", "tar", "eyJ", "token"] {
        try expect(!sanitizedRaw.contains(forbidden), "sanitized raw text omits \(forbidden)")
    }
}

func testMixedCorruptRecordsCountAsFailedAndAlignWithServerAllowlist() throws {
    let serverAllowlist: Set<String> = [
        "dir_missing",
        "sqlite_unavailable",
        "proto_zero",
        "db_locked",
        "parse_failed",
        "read_failed",
        "permission_denied",
        "quota_without_tokens",
        "unknown_error",
    ]
    let now = ISO8601DateFormatter().date(from: "2026-11-12T06:00:00Z")!
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("mixed-corrupt-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }

    func write(_ path: String, _ text: String) throws {
        let file = home.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    // 1. Codex: readable .jsonl file containing 1 valid JSON line + 1 corrupt JSON line
    try write(".codex/sessions/2026/11/12/rollout-mixed.jsonl", "{\"type\":\"session_meta\",\"payload\":{}}\n{corrupt-codex-line\n")

    // 2. Claude: 1 valid assistant usage line + 1 corrupt line
    let validClaude = #"{"type":"assistant","timestamp":"2026-11-12T05:00:00Z","message":{"id":"msg-mixed","usage":{"input_tokens":100,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":20}}}"#
    try write(".claude/projects/p1/mixed.jsonl", validClaude + "\n{corrupt-claude-line\n")

    // 3. Kimi: 1 valid StatusUpdate line + 1 corrupt line
    let validKimi = #"{"timestamp":1794460000,"message":{"type":"StatusUpdate","payload":{"message_id":"k-mixed","token_usage":{"input_other":40,"input_cache_read":10,"input_cache_creation":0,"output":20}}}}"#
    try write(".kimi/sessions/s1/wire.jsonl", validKimi + "\n{corrupt-kimi-line\n")

    // 4. Grok: 1 valid turn_completed line + 1 corrupt line
    let validGrok = #"{"timestamp":1794460000,"params":{"sessionId":"s-mixed","_meta":{"eventId":"ev-mixed"},"update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":60,"outputTokens":15}}}}"#
    try write(".grok/sessions/p1/s1/updates.jsonl", validGrok + "\n{corrupt-grok-line\n")

    // 5. Gemini: 1 valid session header + 1 valid gemini message + 1 corrupt line
    let geminiHeader = #"{"sessionId":"gem-mixed"}"#
    let geminiMsg = #"{"type":"gemini","id":"g1","timestamp":"2026-11-12T05:00:00Z","tokens":{"input":30,"cached":0,"output":10,"total":40}}"#
    try write(".gemini/tmp/proj/chats/mixed.jsonl", geminiHeader + "\n" + geminiMsg + "\n{corrupt-gemini-line\n")

    // 6. Antigravity: 1 corrupt db
    try write(".gemini/antigravity-cli/conversations/corrupt.db", "not-a-sqlite-db")

    let result = ToolTokenUsageCollector().collectWithHealth(home: home, now: now, environment: [:])

    // Valid records in mixed-corrupt files are still preserved (graceful degradation)
    let byTool = Dictionary(uniqueKeysWithValues: result.rows.map { ($0.tool, $0.totalTokens) })
    try expectEqual(byTool["claude"], 120, "claude preserves valid lines from mixed-corrupt file")
    try expectEqual(byTool["kimi"], 70, "kimi preserves valid lines from mixed-corrupt file")
    try expectEqual(byTool["grok"], 75, "grok preserves valid lines from mixed-corrupt file")
    try expectEqual(byTool["gemini"], 40, "gemini preserves valid lines from mixed-corrupt file")

    // Every tool with mixed-corrupt files reports real filesFailed == 1 and server-allowlisted error code
    for tool in ["codex", "claude", "kimi", "grok", "gemini"] {
        let health = try expectUnwrap(result.health.tools[tool], "\(tool) health present")
        try expectEqual(health.filesFailed, 1, "\(tool) counts mixed-corrupt file in filesFailed")
        try expectEqual(health.lastErrorCode, "parse_failed", "\(tool) reports parse_failed for mixed-corrupt file")
        try expect(serverAllowlist.contains(health.lastErrorCode ?? ""), "\(tool) lastErrorCode is in server allowlist")
    }
    let ag = try expectUnwrap(result.health.tools["antigravity"], "antigravity health present")
    try expectEqual(ag.filesFailed, 1, "antigravity counts corrupt db in filesFailed")
    try expectEqual(ag.lastErrorCode, "db_locked", "antigravity reports server-allowlisted db_locked")
    try expect(serverAllowlist.contains(ag.lastErrorCode ?? ""), "antigravity lastErrorCode is in server allowlist")

    // Legacy non-allowlisted codes must never pass sanitizeErrorCode
    for legacy in ["file_unreadable", "json_parse_failed", "partial_scan"] {
        try expectEqual(CollectorHealthReport.sanitizeErrorCode(legacy), "unknown_error", "legacy code \(legacy) is rejected")
    }
}
