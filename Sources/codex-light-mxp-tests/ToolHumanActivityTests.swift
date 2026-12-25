import Foundation
import SQLite3
import CodexTrafficLightCore

func testToolHumanActivityProvenanceAndBoundaries() throws {
    let fixtureURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("test-fixtures/tool-human-events.json")
    let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [String: Any]
    let now = ISO8601DateFormatter().date(from: fixture["now"] as! String)!
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tool-human-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    for (tool, path) in [("claude", ".claude/projects/a/log.jsonl"), ("kimi", ".kimi-code/sessions/a/wire.jsonl"), ("muse", ".local/share/muse/sessions/a/session.jsonl")] {
        let rows = (fixture["rows"] as! [[String: Any]]).filter { $0["tool"] as? String == tool }
        let text = try rows.map { String(data: try JSONSerialization.data(withJSONObject: $0["item"]!), encoding: .utf8)! }.joined(separator: "\n") + "\n"
        for suffix in ["", ".copy"] {
            let file = home.appendingPathComponent(path.replacingOccurrences(of: "/a/", with: "/a\(suffix)/"))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (text + "{\"incomplete\":").write(to: file, atomically: true, encoding: .utf8)
        }
    }
    let collector = ToolHumanActivityCollector(), rows = collector.collect(home: home, now: now)
    try expectEqual(rows.count, 5, "automation and future rows do not create extra days")
    try expect(rows.contains { $0.day == "2026-07-01" }, "retained history older than thirty days is backfilled")
    let claude = rows.first { $0.sessionId.contains("claude") && $0.day == "2026-11-05" }!
    try expectEqual(claude.dayTurnCount, 2, "copied logs, tools, SDK and notifications do not add human turns")
    try expectEqual(claude.firstDayUserAt, "2026-11-05T00:30:00.000Z", "start comes from the earliest verified user")
    try expectEqual(claude.lastDayUserAt, "2026-11-05T01:00:00.000Z", "finish comes from a later verified user")
    try expectEqual(rows.first { $0.sessionId.contains("muse") }?.nightTurnCount, 1, "retained frames count once and unproven Muse sources stay excluded")
    try expectEqual(rows.first { $0.day == "2026-11-05" && $0.sessionId.contains("kimi") }?.lastNightUserAt, "2026-11-05T20:59:00.000Z", "04:59 remains in the previous workday")
    try expectEqual(rows.first { $0.day == "2026-11-06" }?.firstDayUserAt, "2026-11-05T21:00:00.000Z", "05:00 opens the new workday")
    try expectEqual(collector.collect(home: home, now: now), rows, "cached replays are idempotent")
    let cached = try String(contentsOf: home.appendingPathComponent(".wanhe-codex-token/tool-human-cache.json"), encoding: .utf8)
    let encoded = String(data: try JSONEncoder().encode(rows), encoding: .utf8)!
    for secret in ["PRIVATE_MESSAGE", "private-human-id", "private-prompt", home.path] {
        try expect(!cached.contains(secret) && !encoded.contains(secret), "private text, IDs and paths stay out of metadata")
    }

    let desktop = home.appendingPathComponent("Library/Application Support/kimi-desktop/daimon-share/daimon/runtime/kimi-code/home/sessions/a/private-session/agents")
    let start = ISO8601DateFormatter().date(from: "2026-11-02T02:10:00Z")!
    func prompt(_ offset: Int, kind: String = "user", flag: String = "noFlag") -> [String: Any] {
        ["type": "turn.prompt", "origin": ["kind": kind], "input": "PRIVATE_MESSAGE",
         "time": Int(start.timeIntervalSince1970 * 1000) + offset * 1000, flag: true]
    }
    for (agent, items) in [("main", [prompt(0), prompt(10, flag: "automated"), prompt(20, flag: "scheduled"), prompt(30, kind: "unknown")]),
                           ("worker", [prompt(40)])] {
        let folder = desktop.appendingPathComponent(agent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = try items.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n" }.joined()
        try lines.write(to: folder.appendingPathComponent("wire.jsonl"), atomically: true, encoding: .utf8)
    }
    let updated = collector.collect(home: home, now: now)
    let day = updated.first { $0.day == "2026-11-02" && $0.sessionId.contains("kimi") }
    try expectEqual(day?.dayTurnCount, 1, "only the confirmed human prompt from the main agent counts")
    try expectEqual(day?.lastDayUserAt, "2026-11-02T02:10:00.000Z", "background events do not move last activity")
    try expectEqual(collector.collect(home: home, now: now), updated, "desktop activity replays once")
    let saved = try String(contentsOf: home.appendingPathComponent(".wanhe-codex-token/tool-human-cache.json"), encoding: .utf8)
    try expect(!saved.contains("PRIVATE_MESSAGE") && !saved.contains("private-session"), "Kimi content and session IDs stay local and uncached")
}

private func encodeProtoVarint(_ value: UInt64) -> Data {
    var v = value
    var data = Data()
    while true {
        if v < 0x80 {
            data.append(UInt8(v))
            break
        }
        data.append(UInt8((v & 0x7F) | 0x80))
        v >>= 7
    }
    return data
}

private func encodeProtoBytes(field: Int, payload: Data) -> Data {
    var data = encodeProtoVarint(UInt64((field << 3) | 2))
    data.append(encodeProtoVarint(UInt64(payload.count)))
    data.append(payload)
    return data
}

private func encodeProtoTimestamp(seconds: Int64) -> Data {
    var ts = encodeProtoVarint(UInt64((1 << 3) | 0))
    ts.append(encodeProtoVarint(UInt64(seconds)))
    return ts
}

func testToolHumanActivityGrokAndAntigravity() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent("tool-human-grok-ag-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: home) }
    let now = ISO8601DateFormatter().date(from: "2026-12-25T14:00:00Z")!

    func write(_ rel: String, _ text: String) throws {
        let url = home.appendingPathComponent(rel)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    // 1. Grok updates.jsonl: user_message_chunk (same promptIndex deduplicates), automated ignored, plus turn_completed fallback
    let grokT1 = ISO8601DateFormatter().date(from: "2026-12-25T01:10:00Z")! // 09:10 CST
    let grokT2 = ISO8601DateFormatter().date(from: "2026-12-25T09:40:00Z")! // 17:40 CST
    let grokAuto = ISO8601DateFormatter().date(from: "2026-12-25T13:00:00Z")!
    let updatesLines = [
        #"{"timestamp":\#(Int(grokT1.timeIntervalSince1970)),"params":{"sessionId":"private-grok-s1","_meta":{"eventId":"e1","agentTimestampMs":\#(Int(grokT1.timeIntervalSince1970 * 1000))},"update":{"sessionUpdate":"user_message_chunk","_meta":{"promptIndex":0},"content":{"type":"text","text":"SECRET_GROK_PROMPT_1"}}}}"#,
        #"{"timestamp":\#(Int(grokT1.timeIntervalSince1970) + 1),"params":{"sessionId":"private-grok-s1","_meta":{"eventId":"e2","agentTimestampMs":\#(Int(grokT1.timeIntervalSince1970 * 1000) + 500)},"update":{"sessionUpdate":"user_message_chunk","_meta":{"promptIndex":0},"content":{"type":"text","text":"SECRET_GROK_PROMPT_CONT"}}}}"#,
        #"{"timestamp":\#(Int(grokAuto.timeIntervalSince1970)),"automated":true,"params":{"sessionId":"private-grok-s1","_meta":{"eventId":"e3","agentTimestampMs":\#(Int(grokAuto.timeIntervalSince1970 * 1000))},"update":{"sessionUpdate":"user_message_chunk","_meta":{"promptIndex":1},"content":{"type":"text","text":"AUTO_PROMPT"}}}}"#,
        "{corrupted json line"
    ].joined(separator: "\n") + "\n"
    try write(".grok/sessions/proj1/s1/updates.jsonl", updatesLines)

    // Session s2 only has turn_completed
    let turnOnly = #"{"timestamp":\#(Int(grokT2.timeIntervalSince1970)),"params":{"sessionId":"private-grok-s2","_meta":{"eventId":"tc1","agentTimestampMs":\#(Int(grokT2.timeIntervalSince1970 * 1000))},"update":{"sessionUpdate":"turn_completed","prompt_id":"p2"}}}"# + "\n"
    try write(".grok/sessions/proj1/s2/updates.jsonl", turnOnly)

    // ~/.grokbot usage.json fallback on previous day
    try write(".grokbot/sessions/bot1/usage.json", #"{"sessionId":"private-bot-1","updatedAt":"2026-12-24T06:00:00Z","inputTokens":120,"outputTokens":40}"#)

    // 2. Antigravity .db (step_type = 14 user step + non-user step + subagent DB skipped) + standalone .pb fallback
    let agDir = home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    try fm.createDirectory(at: agDir, withIntermediateDirectories: true)
    let agT1 = ISO8601DateFormatter().date(from: "2026-12-25T02:00:00Z")! // 10:00 CST
    let agT2 = ISO8601DateFormatter().date(from: "2026-12-25T10:30:00Z")! // 18:30 CST
    let agMainDB = agDir.appendingPathComponent("private-ag-main.db")
    do {
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(agMainDB.path, &db), SQLITE_OK, "open ag main db")
        defer { if let db { sqlite3_close(db) } }
        let createSQL = """
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB);
        CREATE TABLE parent_references (idx INTEGER PRIMARY KEY, data BLOB);
        """
        try expectEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK, "create ag tables")
        func insertStep(_ idx: Int, _ stepType: Int, _ date: Date) throws {
            let meta = encodeProtoBytes(field: 1, payload: encodeProtoTimestamp(seconds: Int64(date.timeIntervalSince1970)))
            var stmt: OpaquePointer?
            try expectEqual(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, step_type, metadata) VALUES (?, ?, ?)", -1, &stmt, nil), SQLITE_OK, "prepare step")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(idx))
            sqlite3_bind_int64(stmt, 2, Int64(stepType))
            _ = meta.withUnsafeBytes { ptr in
                sqlite3_bind_blob(stmt, 3, ptr.baseAddress, Int32(meta.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            try expectEqual(sqlite3_step(stmt), SQLITE_DONE, "insert step")
        }
        try insertStep(0, 14, agT1)
        try insertStep(1, 15, agT1.addingTimeInterval(60)) // assistant step ignored
        try insertStep(2, 14, agT2)
    }

    // Subagent Antigravity DB should be ignored
    let agSubDB = agDir.appendingPathComponent("private-ag-sub.db")
    do {
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(agSubDB.path, &db), SQLITE_OK, "open ag sub db")
        defer { if let db { sqlite3_close(db) } }
        let createSQL = """
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB);
        CREATE TABLE parent_references (idx INTEGER PRIMARY KEY, data BLOB);
        INSERT INTO parent_references (idx, data) VALUES (0, X'01');
        """
        try expectEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK, "create ag sub tables")
        let meta = encodeProtoBytes(field: 1, payload: encodeProtoTimestamp(seconds: Int64(agT2.addingTimeInterval(3600).timeIntervalSince1970)))
        var stmt: OpaquePointer?
        try expectEqual(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, step_type, metadata) VALUES (0, 14, ?)", -1, &stmt, nil), SQLITE_OK, "prepare sub step")
        defer { sqlite3_finalize(stmt) }
        _ = meta.withUnsafeBytes { ptr in
            sqlite3_bind_blob(stmt, 1, ptr.baseAddress, Int32(meta.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        try expectEqual(sqlite3_step(stmt), SQLITE_DONE, "insert sub step")
    }

    // Corrupted DB must not break collection
    try write(".gemini/antigravity-cli/conversations/corrupt.db", "not-a-sqlite-file")

    // Standalone .pb in ~/.gemini/antigravity/conversations on 2026-12-23
    let agLegacyDir = home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true)
    try fm.createDirectory(at: agLegacyDir, withIntermediateDirectories: true)
    let pbURL = agLegacyDir.appendingPathComponent("legacy-only.pb")
    try Data([0x08, 0x01, 0x10, 0x02]).write(to: pbURL)
    let pbDate = ISO8601DateFormatter().date(from: "2026-12-23T04:00:00Z")!
    try fm.setAttributes([.modificationDate: pbDate], ofItemAtPath: pbURL.path)

    // 3. Zouzhe statev2.sqlite with grok, antigravity, and other thread messages + subagent excluded
    let zouzheDB = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite")
    try fm.createDirectory(at: zouzheDB.deletingLastPathComponent(), withIntermediateDirectories: true)
    do {
        var db: OpaquePointer?
        try expectEqual(sqlite3_open(zouzheDB.path, &db), SQLITE_OK, "open zouzhe db")
        defer { if let db { sqlite3_close(db) } }
        let sql = """
        CREATE TABLE orchestration_v2_projection_threads (
            thread_id TEXT PRIMARY KEY,
            default_provider TEXT,
            provider_instance_id TEXT,
            active_provider_thread_id TEXT,
            payload_json TEXT
        );
        CREATE TABLE orchestration_v2_projection_messages (
            message_id TEXT PRIMARY KEY,
            thread_id TEXT,
            role TEXT,
            streaming INTEGER,
            created_at TEXT,
            payload_json TEXT
        );
        CREATE TABLE orchestration_v2_projection_provider_turns (
            provider_turn_id TEXT PRIMARY KEY,
            thread_id TEXT,
            status TEXT,
            started_at TEXT,
            completed_at TEXT
        );
        INSERT INTO orchestration_v2_projection_threads VALUES
            ('t-grok', 'grok', 'grok', NULL, '{"providerInstanceId":"grok"}'),
            ('t-ag', 'antigravity-local', 'antigravity-local', NULL, '{"providerInstanceId":"antigravity-local"}'),
            ('t-sub', 'antigravity', 'antigravity', NULL, '{"lineage":{"relationshipToParent":"subagent"}}'),
            ('t-other', 'codex', 'codex', NULL, '{"providerInstanceId":"codex"}');
        INSERT INTO orchestration_v2_projection_messages VALUES
            ('m-grok-1', 't-grok', 'user', 0, '2026-12-25T11:15:00Z', '{"createdBy":"user"}'),
            ('m-ag-1', 't-ag', 'user', 0, '2026-12-25T11:45:00Z', '{"createdBy":"user"}'),
            ('m-sub-1', 't-sub', 'user', 0, '2026-12-25T12:30:00Z', '{"createdBy":"user"}'),
            ('m-other-1', 't-other', 'user', 0, '2026-12-25T03:00:00Z', '{"createdBy":"user"}');
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
            ('provider-turn:provider:grok:native-turn:t-fallback', 't-grok-nomessage', 'completed', '2026-12-22T05:00:00Z', '2026-12-22T05:01:00Z'),
            ('provider-turn:provider:antigravity:native-turn:dup', 't-ag', 'completed', '2026-12-25T12:50:00Z', '2026-12-25T12:51:00Z');
        """
        try expectEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, "seed zouzhe db")
    }

    let collector = ToolHumanActivityCollector()
    let rows = collector.collect(home: home, now: now, environment: [:])

    // Verify Grok today: 01:10 (updates.jsonl), 09:40 (turn_completed fallback), 11:15 (zouzhe grok)
    let grokToday = rows.first { $0.sessionId == "tool:grok:human-v1" && $0.day == "2026-12-25" }
    try expectEqual(grokToday?.dayTurnCount, 3, "grok combines updates.jsonl, turn_completed fallback, and zouzhe grok")
    try expectEqual(grokToday?.firstDayUserAt, "2026-12-25T01:10:00.000Z", "grok earliest timestamp comes from updates.jsonl")
    try expectEqual(grokToday?.lastDayUserAt, "2026-12-25T11:15:00.000Z", "grok latest timestamp includes zouzhe grok and excludes automated")

    // Verify Grokbot previous day & Zouzhe turn-only fallback day
    try expect(rows.contains { $0.sessionId == "tool:grok:human-v1" && $0.day == "2026-12-24" }, "grokbot usage.json fallback recorded")
    try expect(rows.contains { $0.sessionId == "tool:grok:human-v1" && $0.day == "2026-12-22" }, "zouzhe grok provider_turns fallback recorded when thread has no messages")

    // Verify Antigravity today: 02:00, 10:30 (native .db step_type=14), 11:45 (zouzhe antigravity); subagent & dup turn excluded
    let agToday = rows.first { $0.sessionId == "tool:antigravity:human-v1" && $0.day == "2026-12-25" }
    try expectEqual(agToday?.dayTurnCount, 3, "antigravity combines native db user steps and zouzhe antigravity without subagent or dup turns")
    try expectEqual(agToday?.firstDayUserAt, "2026-12-25T02:00:00.000Z", "antigravity start comes from earliest step_type 14")
    try expectEqual(agToday?.lastDayUserAt, "2026-12-25T11:45:00.000Z", "antigravity finish includes zouzhe antigravity and ignores subagent")

    // Verify Antigravity standalone .pb fallback
    try expect(rows.contains { $0.sessionId == "tool:antigravity:human-v1" && $0.day == "2026-12-23" }, "standalone .pb fallback recorded")

    // Verify non-grok/antigravity Zouzhe thread remains tool:zouzhe:human-v1
    try expect(rows.contains { $0.sessionId == "tool:zouzhe:human-v1" && $0.day == "2026-12-25" }, "other zouzhe threads stay under tool:zouzhe:human-v1")

    // Verify idempotency, latestLogChange, and privacy
    try expectEqual(collector.collect(home: home, now: now, environment: [:]), rows, "cached replay is idempotent")
    try expect(collector.latestLogChange(home: home, environment: [:]) != nil, "latestLogChange detects grok/antigravity files")

    let cacheText = try String(contentsOf: home.appendingPathComponent(".wanhe-codex-token/tool-human-cache.json"), encoding: .utf8)
    let encodedText = String(data: try JSONEncoder().encode(rows), encoding: .utf8)!
    for secret in ["SECRET_GROK_PROMPT", "private-grok-s1", "private-bot-1", "private-ag-main", home.path] {
        try expect(!cacheText.contains(secret) && !encodedText.contains(secret), "private text, IDs and paths stay out of cache and payload: \(secret)")
    }
}
