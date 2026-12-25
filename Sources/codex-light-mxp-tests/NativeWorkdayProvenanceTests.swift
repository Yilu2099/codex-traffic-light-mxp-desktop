import Foundation
import CodexTrafficLightCore

private func nativeFixtureLine(_ type: String, _ payload: [String: Any], at: String = "2026-10-14T17:00:00Z") throws -> Data {
    var value = try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": at, "payload": payload])
    value.append(10); return value
}
private func nativeStart(_ trigger: String) throws -> Data {
    try nativeFixtureLine("event_msg", ["type": "task_started", "turn_id": "fixture-turn", "turn_attribution": ["turn_trigger": trigger]])
}
private func nativeMessage(_ id: String, at: String, text: String = "fixture input") throws -> Data {
    try nativeFixtureLine("response_item", ["type": "message", "role": "user", "id": id, "content": [["type": "input_text", "text": text]]], at: at)
}
private func nativeFixtureHome() throws -> (URL, URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-v3-\(UUID().uuidString)")
    let sessions = root.appendingPathComponent("codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    return (root, sessions.appendingPathComponent("rollout-fixture.jsonl"), root.appendingPathComponent("grind.json"))
}
private func nativeRoot() throws -> Data {
    try nativeFixtureLine("session_meta", ["source": "vscode", "id": "fixture-session"])
}
private func nativeAppend(_ value: Data, to file: URL) throws {
    let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
    try handle.seekToEnd(); try handle.write(contentsOf: value)
}

func testNativeWorkdayProvenanceSeparatesUnknownAndAutomation() throws {
    let (root, file, _) = try nativeFixtureHome(); defer { try? FileManager.default.removeItem(at: root) }
    var rows = try nativeRoot()
    rows.append(try nativeMessage("unknown", at: "2026-10-14T16:00:00Z"))
    rows.append(try nativeStart("composer"))
    rows.append(try nativeMessage("human", at: "2026-10-14T17:00:00Z"))
    rows.append(try nativeMessage("page", at: "2026-10-14T20:59:00Z", text: "<external_codex_apps_open_page>{\"page_id\":null}</external_codex_apps_open_page>"))
    rows.append(try nativeStart("goal"))
    rows.append(try nativeMessage("automatic", at: "2026-10-14T20:58:00Z"))
    rows.append(try nativeMessage("steer", at: "2026-10-14T20:58:30Z"))
    try rows.write(to: file)
    let report = CodexGrindHistoryCollector().collectDetailed(codexHome: root.appendingPathComponent("codex"), now: DotInputCollector.parse("2026-10-14T20:59:30Z")!)
    try expect(report.coverageComplete, "complete full scan provides authoritative correction coverage")
    try expectEqual(report.sessions.count, 1, "only composer message belongs to confirmed sessions")
    try expectEqual(report.sessions.first?.lastNightUserAt, "2026-10-14T17:00:00.000Z", "automatic or synthetic page cannot extend finish")
    try expectEqual(report.sessions.first?.inputProvenance, "user_submission", "confirmed source remains explicit")
    try expectEqual(report.legacyUnknownSessions.first?.nightTurnCount, 2, "old unknown and unproven steering stay separate")
    try expectEqual(report.legacyUnknownSessions.first?.inputProvenance, "legacy_unknown", "unknown cannot be uploaded as confirmed")
    var subagent = try nativeFixtureLine("session_meta", ["source": ["subagent": ["thread_spawn": ["depth": 1]]]])
    subagent.append(try nativeRoot()) // Forked context repeats parent metadata after the subagent header.
    subagent.append(try nativeStart("composer")); subagent.append(try nativeMessage("copied", at: "2026-10-14T20:59:00Z"))
    try subagent.write(to: file)
    let isolated = CodexGrindHistoryCollector().collectDetailed(codexHome: root.appendingPathComponent("codex"), now: DotInputCollector.parse("2026-10-14T20:59:30Z")!)
    try expect(isolated.sessions.isEmpty && isolated.legacyUnknownSessions.isEmpty, "parent session metadata inside a subagent cannot reset the exclusion boundary")
}

func testNativeWorkdayMigrationOutboxAndCursorAttribution() throws {
    let (root, file, state) = try nativeFixtureHome(); defer { try? FileManager.default.removeItem(at: root) }
    var rows = try nativeRoot(); rows.append(try nativeStart("composer")); rows.append(try nativeMessage("human", at: "2026-10-14T17:00:00Z")); rows.append(try nativeStart("goal"))
    try rows.write(to: file)
    let stale: [String: Any] = ["initialized": true, "updatedAt": "2026-10-14T20:59:00Z", "fileOffsets": [file.lastPathComponent: rows.count], "collectionVersion": 2,
        "pendingHistory": [["grindDay": "2026-10-14", "nightGrindTime": "04:59"]]]
    try JSONSerialization.data(withJSONObject: stale).write(to: state)
    let collector = CodexGrindHistoryCollector(), home = root.appendingPathComponent("codex"), now = DotInputCollector.parse("2026-10-14T20:59:30Z")!
    let first = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expect(first.coverageComplete, "v2 migration fully replays before advancing cursors")
    try expectEqual(first.history.first?.nightGrindTime, "01:00", "pre-provenance polluted pending finish is replaced")
    try nativeAppend(try nativeMessage("goal-auto", at: "2026-10-14T20:58:00Z"), to: file)
    let pending = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expectEqual(pending.sessions, first.sessions, "complete snapshot freezes until successful acknowledgement")
    try expect(pending.coverageComplete, "failed upload must retain its complete coverage")
    collector.acknowledgeUploaded(stateURL: state)
    let delta = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expect(delta.sessions.isEmpty && delta.legacyUnknownSessions.isEmpty, "persisted goal trigger excludes first automatic row across poll boundary")
    try expect(!delta.coverageComplete, "incremental append never claims full historical replacement")
    try nativeAppend(try nativeStart("composer"), to: file)
    _ = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try nativeAppend(try nativeMessage("later-human", at: "2026-10-14T20:58:30Z"), to: file)
    let human = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expectEqual(human.sessions.first?.lastNightUserAt, "2026-10-14T20:58:30.000Z", "composer attribution survives a cursor boundary")
    let encoded = String(data: try Data(contentsOf: state), encoding: .utf8)!
    try expect(!encoded.contains("fixture input"), "persistent state never stores source text")
    collector.acknowledgeUploaded(stateURL: state)
    try nativeAppend(try nativeMessage("future-human", at: "2026-10-14T21:06:00Z"), to: file)
    let early = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expect(early.sessions.isEmpty, "future row beyond 5-minute clock tolerance waits without inventing a present-time interaction")
    let later = collector.collectIncremental(codexHome: home, now: DotInputCollector.parse("2026-10-14T21:07:00Z")!, stateURL: state)
    try expectEqual(later.sessions.first?.firstDayUserAt, "2026-10-14T21:06:00.000Z", "future row remains at the cursor and is counted after its real time arrives")

    // A deployed v3 client may have an unacknowledged complete snapshot, or have
    // uploaded it before the server retained its scope. Both require a fresh v4 replay.
    for oldComplete in [false, true] {
        var old = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
        old["collectionVersion"] = 3
        old["coverageComplete"] = oldComplete
        try JSONSerialization.data(withJSONObject: old).write(to: state)
        if !oldComplete {
            try nativeAppend(try nativeMessage("after-v3-snapshot", at: "2026-10-14T21:07:50Z"), to: file)
        }
        let sourceBefore = try Data(contentsOf: file)
        let migrated = collector.collectIncremental(codexHome: home, now: DotInputCollector.parse("2026-10-14T21:08:00Z")!, stateURL: state)
        try expect(migrated.coverageComplete, "v3 migration must re-establish complete coverage even when its old outbox was already complete")
        try expectEqual(migrated.coverageEndDay, "2026-10-15", "migration recomputes the current full scope rather than replaying stale coverage")
        try expectEqual(migrated.sessions.reduce(0) { $0 + $1.dayTurnCount + $1.nightTurnCount }, 4, "migration replays both original inputs and new source rows without retaining automatic activity")
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
        try expectEqual(saved["collectionVersion"] as? Int, 4, "successful migration advances its persistent collection version")
        try expectEqual(try Data(contentsOf: file), sourceBefore, "coverage migration is read-only against conversation files")
        let retry = collector.collectIncremental(codexHome: home, now: DotInputCollector.parse("2026-10-14T21:09:00Z")!, stateURL: state)
        try expectEqual(retry.sessions, migrated.sessions, "new complete scope remains in the durable outbox until acknowledgement")
        try expectEqual(retry.coverageThroughAt, migrated.coverageThroughAt, "retry cannot change the captured scope timestamp")
    }
}

func testNativeWorkdayPartialReplayNeverClaimsCoverage() throws {
    let (root, file, state) = try nativeFixtureHome(); defer { try? FileManager.default.removeItem(at: root) }
    var rows = try nativeRoot(); rows.append(try nativeStart("composer"))
    var partial = try nativeMessage("partial", at: "2026-10-14T17:00:00Z"); partial.removeLast(); rows.append(partial)
    try rows.write(to: file)
    let collector = CodexGrindHistoryCollector(), now = DotInputCollector.parse("2026-10-14T20:00:00Z")!, home = root.appendingPathComponent("codex")
    let first = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expect(!first.coverageComplete && first.sessions.isEmpty, "partial JSONL row is neither activity nor complete coverage")
    collector.acknowledgeUploaded(stateURL: state)
    try nativeAppend(Data([10]), to: file)
    let complete = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expect(complete.coverageComplete, "completed EOF row retries full replay rather than permanently losing correction coverage")
    try expectEqual(complete.sessions.first?.nightTurnCount, 1, "completed source row counts once")
    try checkNativeWorkdayLargeScreenshotRowBoundaries()
}


private func nativeScreenshotMessage(imageBytes: Int) throws -> Data {
    try nativeFixtureLine("response_item", ["type": "message", "role": "user", "id": "screenshot-user",
        "content": [["type": "input_text", "text": "PRIVATE-SCREENSHOT-PROMPT"],
                    ["type": "input_image", "image_url": "data:image/png;base64," + String(repeating: "A", count: imageBytes)]]],
        at: "2026-10-14T17:03:04Z")
}

private func checkNativeWorkdayLargeScreenshotRowBoundaries() throws {
    let (root, file, state) = try nativeFixtureHome(); defer { try? FileManager.default.removeItem(at: root) }
    let collector = CodexGrindHistoryCollector(), home = root.appendingPathComponent("codex"), now = DotInputCollector.parse("2026-10-14T20:00:00Z")!
    var header = try nativeRoot(); header.append(try nativeStart("composer")); try header.write(to: file)
    let baseline = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expect(baseline.coverageComplete, "initial attributed screenshot session establishes full baseline")
    collector.acknowledgeUploaded(stateURL: state)
    let screenshot = try nativeScreenshotMessage(imageBytes: 5 * 1024 * 1024)
    try expect(screenshot.count > 4 * 1024 * 1024, "screenshot regression must exceed the former row limit")
    try nativeAppend(screenshot, to: file)
    let partial = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expect(partial.sessions.isEmpty && !partial.coverageComplete, "first bounded incremental chunk cannot fabricate a partial screenshot input")
    let incremental = collector.collectIncremental(codexHome: home, now: now, stateURL: state)
    try expectEqual(incremental.sessions.first?.lastNightUserAt, "2026-10-14T17:03:04.000Z", "large screenshot reassembles on the next poll with its original send time")
    try expectEqual(incremental.sessions.first?.nightTurnCount, 1, "large screenshot counts once rather than counting payload fragments")
    let full = collector.collectDetailed(codexHome: home, now: now)
    try expect(full.coverageComplete, "valid screenshot above four MiB must not block full coverage")
    try expectEqual(full.sessions.first?.lastNightUserAt, "2026-10-14T17:03:04.000Z", "full replay and incremental recovery agree on original input timestamp")
    let disk = try Data(contentsOf: state)
    let text = String(data: disk, encoding: .utf8)!
    try expect(disk.count < 64 * 1024 && !text.contains("PRIVATE-SCREENSHOT") && !text.contains("data:image") && !text.contains(String(repeating: "A", count: 128)), "incremental state keeps only offsets and attribution, never screenshot or prompt content")
    collector.acknowledgeUploaded(stateURL: state)
    try expect(collector.collectIncremental(codexHome: home, now: now, stateURL: state).sessions.isEmpty, "acknowledged screenshot cannot be replayed")

    var tooLarge = header
    tooLarge.append(try nativeScreenshotMessage(imageBytes: 32 * 1024 * 1024))
    tooLarge.append(try nativeStart("composer"))
    tooLarge.append(try nativeMessage("after-oversize", at: "2026-10-14T17:10:00Z"))
    try tooLarge.write(to: file)
    let limited = collector.collectDetailed(codexHome: home, now: now)
    try expect(!limited.coverageComplete, "row exceeding the bounded 32 MiB ceiling cannot claim complete coverage")
    try expectEqual(limited.sessions.first?.nightTurnCount, 1, "over-limit row is excluded while a later complete attributed input remains observable")
    try expectEqual(limited.sessions.first?.lastNightUserAt, "2026-10-14T17:10:00.000Z", "oversized attachment cannot move or replace the subsequent real input time")

    var invalid = header; invalid.append(Data("{invalid-json}\n".utf8)); try invalid.write(to: file)
    try expect(!collector.collectDetailed(codexHome: home, now: now).coverageComplete, "raising attachment ceiling must not waive malformed JSON coverage checks")
}
