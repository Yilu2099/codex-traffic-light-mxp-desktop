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
