import Foundation
import CodexTrafficLightCore
import CryptoKit
import Dispatch
import SQLite3

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) throws {
    if actual != expected {
        throw TestFailure(description: "\(message): expected \(expected), got \(actual)")
    }
}

func expect(_ condition: Bool, _ message: String) throws {
    if !condition {
        throw TestFailure(description: message)
    }
}

func testRankingToolTokenBreakdownDecoding() throws {
    let payload = #"{"id":"zlu","name":"张璐","tokens":9000,"sessions":1,"tools":["codex","claude","kimi"],"toolTokens":{"codex":6000,"claude":2000,"kimi":1000}}"#
    let member = try JSONDecoder().decode(TeamRankingMember.self, from: Data(payload.utf8))
    try expectEqual(member.toolTokens?["claude"], 2000, "badge must use the tool breakdown rather than the member total")
    try expectEqual(member.toolTokens?["kimi"], 1000, "each badge retains its own count")
    let legacy = #"{"id":"zlu","name":"张璐","tokens":9000,"sessions":1}"#
    let older = try JSONDecoder().decode(TeamRankingMember.self, from: Data(legacy.utf8))
    try expectEqual(older.toolTokens, nil, "missing breakdown stays unknown instead of becoming zero")
    try expectEqual(member.badgeToolGroups, [["codex"], ["claude"], ["kimi"]], "Codex appears once, sorted by actual usage")
    try expectEqual(older.badgeToolGroups, [], "a member total alone cannot identify a tool")
    var mixed = older
    mixed.primaryQuotaTool = "antigravity"
    mixed.toolTokens = ["codex": 3000, "antigravity": 6000, "kimi": 0]
    try expectEqual(mixed.badgeToolGroups, [["antigravity"], ["codex"]], "a Gemini primary quota does not hide Codex")
    mixed.toolTokens = ["gemini": 6000, "codex": 2000, "antigravity": 1000]
    try expectEqual(mixed.badgeToolGroups, [["gemini", "antigravity"], ["codex"]], "CLI and Antigravity share one icon and preserve both sources")
    mixed.toolTokens = ["codex": 4000, "antigravity": 3000, "gemini": 2000]
    try expectEqual(mixed.badgeToolGroups, [["codex"], ["antigravity", "gemini"]], "only individual usage controls icon order")
    mixed.toolTokens = ["gemini": 9000]
    try expectEqual(mixed.badgeToolGroups, [["gemini"]], "a CLI-only badge keeps the CLI token key")
    mixed.toolTokens = ["kimi": 9000, "codex": 0]
    mixed.primaryQuotaTool = "codex"
    try expectEqual(mixed.badgeToolGroups, [["kimi"]], "a Codex primary quota must not create a badge")
    mixed.toolTokens = nil
    mixed.tools = ["codex", "codex"]
    try expectEqual(mixed.badgeToolGroups, [["codex"]], "legacy declared tools without counts still appear once")
}

func testTeamRosterMergeToleratesCaseDuplicatesAndKeepsNewMembers() throws {
    let payload = #"[{"id":"ZLU","name":"张璐","tokens":900,"sessions":3},{"id":"zlu","name":"重复","tokens":1,"sessions":1},{"id":"newbie","name":"新人","tokens":50,"sessions":1}]"#
    let incoming = try JSONDecoder().decode([TeamRankingMember].self, from: Data(payload.utf8))
    let roster: [TeamRoster.Entry] = [("zlu", "张璐", "58.png"), ("qiubo", "仇博", "193.png")]
    let merged = TeamRoster.merge(incoming, roster: roster)
    try expectEqual(merged.map { $0.id.lowercased() }, ["zlu", "newbie", "qiubo"], "duplicates collapse, server-only member stays, roster gap stays last")
    try expectEqual(merged[0].tokens, 900, "first server copy wins over a case-variant duplicate")
    try expectEqual(merged[2].name, "仇博", "missing roster member keeps its placeholder")
    try expectEqual(merged[2].avatar, "/avatars/193.png", "placeholder keeps roster avatar")
    try expectEqual(TeamRoster.entry(for: "QiuBo", in: roster)?.name, "仇博", "roster lookup ignores case")
}

func testCommandContract() throws {
    try expectEqual(CommandContract.clientCommandName, "codex-light-mxp", "client command should preserve installed name")
    try expectEqual(CommandContract.quotaCommandName, "quota", "quota command should be named quota")
    try expectEqual(CommandContract.auditCommandName, "audit", "audit command should be named audit")
}

func testGrindDisplayFormatterUsesConciseLabels() throws {
    try expectEqual(GrindDisplayFormatter.start(nil), "待开工", "missing start should show only the waiting label")
    try expectEqual(GrindDisplayFormatter.start(""), "待开工", "empty start should show only the waiting label")
    try expectEqual(GrindDisplayFormatter.start("08:15"), "开工 08:15", "known start should retain its time")
    try expectEqual(GrindDisplayFormatter.finish(nil), "收工未记录", "missing finish should use a natural empty state")
    try expectEqual(GrindDisplayFormatter.finish("00:49"), "收工 00:49", "finish should not repeat yesterday")
}

func testWorkdayStatusTracksLatestHumanMessage() throws {
    let parser = ISO8601DateFormatter()
    let cases: [(String, String?, String, String)] = [
        ("2026-09-28T03:31:00+08:00", "2026-09-27T19:30:40.246Z", "进行中", "new message overrides previous finish"),
        ("2026-09-28T03:31:00+08:00", "2026-09-27T19:01:00Z", "进行中", "thirty minute boundary stays active"),
        ("2026-09-28T03:31:01+08:00", "2026-09-27T19:01:00Z", "03:01", "idle shows last message without claiming finish"),
        ("2026-09-28T00:10:00+08:00", "2026-09-27T15:20:00Z", "23:20", "midnight retains previous evening"),
        ("2026-09-28T04:59:59+08:00", "2026-09-27T20:50:00Z", "进行中", "workday continues until five"),
        ("2026-09-28T05:00:00+08:00", "2026-09-27T20:50:00Z", "收工 00:16", "morning uses settled field"),
        ("2026-09-28T13:59:59+08:00", "2026-09-28T05:50:00Z", "收工 00:16", "morning contract matches website"),
        ("2026-09-28T14:00:00+08:00", "2026-09-28T05:50:00Z", "进行中", "afternoon switches to current status"),
        ("2026-09-28T14:00:00+08:00", "2026-09-28T06:00:01Z", "未记录", "future timestamp is invalid"),
        ("2026-09-28T14:00:00+08:00", "2026-09-27T20:59:59Z", "未记录", "previous workday cannot imply current activity"),
        ("2026-09-28T14:00:00+08:00", nil, "未记录", "missing human timestamp cannot use background activity"),
        ("2026-09-28T14:00:00+08:00", "invalid", "未记录", "malformed timestamp is safe"),
    ]
    for (now, message, expected, reason) in cases {
        try expectEqual(GrindDisplayFormatter.status(lastMessageAt: message, previousFinish: "00:16", now: parser.date(from: now)!), expected, reason)
    }
    let payload = #"{"id":"zlu","name":"张璐","tokens":0,"sessions":1,"lastMessageAt":"2026-09-27T19:30:40.246Z","nightGrindTime":"00:16"}"#
    let member = try JSONDecoder().decode(TeamRankingMember.self, from: Data(payload.utf8))
    try expectEqual(member.lastMessageAt, "2026-09-27T19:30:40.246Z", "API timestamp must survive decoding")
    let legacy = #"{"id":"zlu","name":"张璐","tokens":0,"sessions":1}"#
    let older = try JSONDecoder().decode(TeamRankingMember.self, from: Data(legacy.utf8))
    try expectEqual(older.lastMessageAt, nil, "older payloads still decode")
}

func testQuotaSnapshotClampsPercentValues() throws {
    let updatedAt = Date(timeIntervalSince1970: 1_234)

    let high = QuotaSnapshot(
        weeklyRemainingPercent: 101,
        source: "test",
        updatedAt: updatedAt
    )
    try expectEqual(high.weeklyRemainingPercent, 100, "weekly quota should clamp high values")

    let low = QuotaSnapshot(
        weeklyRemainingPercent: -1,
        source: "test",
        updatedAt: updatedAt
    )
    try expectEqual(low.weeklyRemainingPercent, 0, "weekly quota should clamp low values")

    let fiveHour = QuotaSnapshot(
        fiveHourRemainingPercent: 112,
        primaryWindow: .fiveHour,
        source: "test",
        updatedAt: updatedAt
    )
    try expectEqual(fiveHour.fiveHourRemainingPercent, 100, "5-hour quota should clamp high values")
    try expectEqual(fiveHour.preferredWindow?.kind, .fiveHour, "5-hour-only quota should become the preferred window")
}

func testQuotaSnapshotStoresResetDates() throws {
    let updatedAt = Date(timeIntervalSince1970: 1_234)
    let weeklyReset = Date(timeIntervalSince1970: 2_400)

    let quota = QuotaSnapshot(
        weeklyRemainingPercent: 0,
        weeklyResetsAt: weeklyReset,
        source: "test",
        updatedAt: updatedAt
    )

    try expectEqual(quota.weeklyResetsAt, weeklyReset, "weekly reset date should be stored")
}

func testQuotaExtractorReadsTopLevelSnakeCase() throws {
    let data = """
    {
      "weekly_remaining_percent": 48
    }
    """.data(using: .utf8)!

    let values = QuotaExtractor.extract(from: data)

    try expectEqual(values?.weeklyRemainingPercent, 48, "extractor should read snake_case weekly percent")
}

func testQuotaExtractorReadsNestedCamelCaseAndClamps() throws {
    let data = """
    {
      "rateLimits": {
        "weeklyRemainingPercent": -4
      }
    }
    """.data(using: .utf8)!

    let values = QuotaExtractor.extract(from: data)

    try expectEqual(values?.weeklyRemainingPercent, 0, "extractor should clamp low weekly percent")
}

func testQuotaExtractorReadsQuotaAndRateLimitsNesting() throws {
    let quotaData = """
    {
      "metadata": {
        "quota": {
          "weekly_remaining_percent": 36
        }
      }
    }
    """.data(using: .utf8)!
    let rateLimitsData = """
    {
      "payload": {
        "rate_limits": {
          "weekly_remaining_percent": "35"
        }
      }
    }
    """.data(using: .utf8)!

    try expectEqual(QuotaExtractor.extract(from: quotaData)?.weeklyRemainingPercent, 36, "extractor should recurse into quota objects")
    try expectEqual(QuotaExtractor.extract(from: rateLimitsData)?.weeklyRemainingPercent, 35, "extractor should parse numeric string percents")
}

func testQuotaExtractorRejectsSparkLimit() throws {
    let data = """
    {
      "rateLimits": {
        "limit_id": "codex_bengalfox",
        "limit_name": "GPT-5.3-Codex-Spark",
        "weekly_remaining_percent": 100,
        "weekly_resets_at": 1788011074
      }
    }
    """.data(using: .utf8)!

    try expectEqual(QuotaExtractor.extract(from: data), nil, "hook quota extraction must ignore Spark's independent limit")
}

func testQuotaExtractorRequiresBothWindows() throws {
    let data = """
    {
      "quota": {
        "unrelated_percent": 72
      }
    }
    """.data(using: .utf8)!

    try expectEqual(QuotaExtractor.extract(from: data) == nil, true, "extractor should ignore incomplete quota data")
}

func testQuotaExtractorAllowsFiveHourOnlyData() throws {
    let data = #"{"quota":{"fiveHourRemainingPercent":72,"fiveHourResetsAt":1781275400,"primaryWindow":"five_hour"}}"#.data(using: .utf8)!
    let quota = QuotaExtractor.extract(from: data)

    try expectEqual(quota?.fiveHourRemainingPercent, 72, "extractor should read a 5-hour-only allowance")
    try expectEqual(quota?.weeklyRemainingPercent, nil, "5-hour-only allowance must not invent a weekly value")
    try expectEqual(quota?.primaryWindow, .fiveHour, "extractor should preserve the official primary window")
}

func testQuotaExtractorReadsZeroPercentAndResetDates() throws {
    let data = """
    {
      "quota": {
        "weekly_remaining_percent": 0,
        "weekly_resets_at": 1781275400
      }
    }
    """.data(using: .utf8)!

    let quota = QuotaExtractor.extract(from: data)

    try expectEqual(quota?.weeklyRemainingPercent, 0, "extractor should read exhausted weekly quota")
    try expectEqual(quota?.weeklyResetsAt, Date(timeIntervalSince1970: 1_781_275_400), "extractor should read weekly reset date")
}

func testQuotaExtractorReadsSupportedMembershipPlanOnly() throws {
    let supported = #"{"weekly_remaining_percent":42,"planType":"prolite"}"#.data(using: .utf8)!
    let unsupported = #"{"weekly_remaining_percent":42,"planType":"unknown"}"#.data(using: .utf8)!

    try expectEqual(QuotaExtractor.extract(from: supported)?.planType, "prolite", "extractor should preserve an official supported membership plan")
    try expectEqual(QuotaExtractor.extract(from: unsupported)?.planType, nil, "extractor should drop unrecognized membership values")
}

func testStateSnapshotDecodesOldJSONWithoutQuota() throws {
    let data = """
    {
      "aggregate_state": "idle",
      "updated_at": 1000,
      "tasks": {}
    }
    """.data(using: .utf8)!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let snapshot = try decoder.decode(StateSnapshot.self, from: data)

    try expectEqual(snapshot.updatedAt, Date(timeIntervalSince1970: 1_000), "old JSON should decode updated_at")
    try expectEqual(snapshot.quota == nil, true, "old JSON without quota should decode nil quota")
}

func testStateSnapshotMigratesLegacyCodexProviderQuota() throws {
    let data = """
    {
      "updated_at": 1000,
      "provider_quotas": {
        "codex": {
          "source": "legacy",
          "updated_at": 1100,
          "weekly_remaining_percent": 28,
          "weekly_resets_at": 2000
        }
      }
    }
    """.data(using: .utf8)!
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .secondsSince1970

    let snapshot = try decoder.decode(StateSnapshot.self, from: data)

    try expectEqual(snapshot.quota?.weeklyRemainingPercent, 28, "legacy codex quota should migrate")
    try expectEqual(snapshot.quota?.source, "legacy", "legacy source should migrate")
    try expectEqual(snapshot.quota?.weeklyResetsAt, Date(timeIntervalSince1970: 2_000), "legacy reset should migrate")
}

func testStateFileContainsOnlyCurrentQuotaKeys() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("codex-light-mxp-json-tests-\(UUID().uuidString)", isDirectory: true)
    let stateURL = directory.appendingPathComponent("state.json")
    let store = StateStore(stateURL: stateURL)
    _ = try store.updateQuota(
        weeklyPercent: 47,
        weeklyResetsAt: Date(timeIntervalSince1970: 4_000),
        source: "test",
        now: Date(timeIntervalSince1970: 3_000)
    )

    let body = try String(contentsOf: stateURL, encoding: .utf8)
    try expect(body.contains("\"weekly_remaining_percent\""), "state should contain weekly quota")
    try expect(!body.contains("aggregate_state") && !body.contains("provider_quotas") && !body.contains("tasks"), "state should not persist removed traffic-light data")
}

func testStateStoreRejectsImpossibleFullQuotaBeforeKnownReset() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-quota-anomaly-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = StateStore(stateURL: root.appendingPathComponent("state.json"))
    let now = Date(timeIntervalSince1970: 1_780_000_000)
    let knownReset = now.addingTimeInterval(2 * 86_400)
    let wrongReset = now.addingTimeInterval(7 * 86_400)
    _ = try store.updateQuota(
        weeklyPercent: 28,
        weeklyResetsAt: knownReset,
        source: "legacy-unverified",
        now: now
    )
    let protected = try store.updateQuota(
        weeklyPercent: 100,
        weeklyResetsAt: wrongReset,
        source: "legacy-unverified",
        now: now.addingTimeInterval(60)
    )
    try expectEqual(protected.quota?.weeklyRemainingPercent, 28, "impossible 100 percent should keep previous quota")
    try expectEqual(protected.quota?.weeklyResetsAt, knownReset, "impossible reset jump should keep previous reset")
    let anomalies = store.readQuotaAnomalies()
    try expectEqual(anomalies.count, 1, "rejected quota should be recorded locally")
    try expectEqual(anomalies.first?.rejected.weeklyRemainingPercent, 100, "rejected value should remain auditable")
    try expectEqual(anomalies.first?.reason, "unexpected_full_quota_before_known_reset", "rejection reason should be explicit")
}

func testStateStoreAcceptsOfficialCodexReset() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-official-reset-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = StateStore(stateURL: root.appendingPathComponent("state.json"))
    let now = Date(timeIntervalSince1970: 1_780_000_000)
    _ = try store.updateQuota(
        weeklyPercent: 28,
        weeklyResetsAt: now.addingTimeInterval(2 * 86_400),
        source: CodexSessionQuotaCollector.source,
        limitID: CodexSessionQuotaCollector.primaryLimitID,
        now: now
    )
    let reset = try store.updateQuota(
        weeklyPercent: 100,
        weeklyResetsAt: now.addingTimeInterval(7 * 86_400),
        source: CodexSessionQuotaCollector.source,
        limitID: CodexSessionQuotaCollector.primaryLimitID,
        now: now.addingTimeInterval(60)
    )

    try expectEqual(reset.quota?.weeklyRemainingPercent, 100, "an exact Codex source should accept an official reset")
    try expectEqual(reset.quota?.weeklyResetsAt, now.addingTimeInterval(7 * 86_400), "official reset should keep the latest reset window")
    try expectEqual(store.readQuotaAnomalies().count, 0, "official Codex resets should not be recorded as anomalies")
}

func testStateStoreKeepsMembershipPlanAcrossSparseQuotaUpdates() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-membership-plan-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = StateStore(stateURL: root.appendingPathComponent("state.json"))
    _ = try store.updateQuota(
        weeklyPercent: 40,
        source: CodexAppServerQuotaCollector.source,
        limitID: CodexSessionQuotaCollector.primaryLimitID,
        planType: "prolite",
        now: Date(timeIntervalSince1970: 1_000)
    )
    let sparse = try store.updateQuota(
        weeklyPercent: 39,
        source: CodexSessionQuotaCollector.source,
        limitID: CodexSessionQuotaCollector.primaryLimitID,
        now: Date(timeIntervalSince1970: 1_001)
    )

    try expectEqual(sparse.quota?.planType, "prolite", "a sparse rolling quota update should not erase a known official membership plan")
}

func testHookLogLineIncludesEventAndTask() throws {
    let entry = HookLogEntry(
        timestamp: Date(timeIntervalSince1970: 5_000),
        eventName: "Stop",
        taskID: "session:abc",
        workspace: "/tmp/project",
        result: "ok",
        detail: nil
    )

    let line = HookLogger.format(entry)
    if !line.contains("event=Stop")
        || !line.contains("task=session:abc")
        || !line.contains("workspace=/tmp/project")
        || !line.contains("result=ok") {
        throw TestFailure(description: "hook log line should include event, task, workspace, and result: \(line)")
    }
}

func testHookLogLineIncludesQuotaSummary() throws {
    let entry = HookLogEntry(
        timestamp: Date(timeIntervalSince1970: 5_001),
        eventName: "PreToolUse",
        taskID: "session:abc",
        workspace: "/tmp/project",
        result: "ok",
        detail: nil,
        quotaSummary: "48%"
    )

    let line = HookLogger.format(entry)

    if !line.contains("quota=48%") {
        throw TestFailure(description: "hook log line should include quota summary: \(line)")
    }
}

func testHookBridgeUpdatesQuotaAndProjectAudit() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("codex-light-mxp-hook-quota-tests-\(UUID().uuidString)", isDirectory: true)
    let store = StateStore(stateURL: directory.appendingPathComponent("state.json"))
    let input = """
    {
      "hook_event_name": "PreToolUse",
      "session_id": "abc",
      "cwd": "/tmp/project",
      "quota": {
        "weeklyRemainingPercent": 47
      }
    }
    """.data(using: .utf8)!

    let result = try HookBridge.apply(
        input: input,
        fallbackName: "PreToolUse",
        store: store,
        now: Date()
    )
    let snapshot = store.read()

    try expectEqual(result.quotaSummary, "周 47%", "hook bridge should report the actual quota window")
    try expectEqual(snapshot.quota?.weeklyRemainingPercent, 47, "hook bridge should update weekly quota")
    try expectEqual(snapshot.quota?.source, "codex-hook", "hook bridge should mark quota source")
    try expectEqual(result.recordedProject, true, "hook bridge should record current project")
}

func testHookBridgeQuotaOnlyEventDoesNotRecordProject() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("codex-light-mxp-quota-only-hook-tests-\(UUID().uuidString)", isDirectory: true)
    let store = StateStore(stateURL: directory.appendingPathComponent("state.json"))
    let now = Date()
    let input = """
    {
      "hook_event_name": "account/rateLimits/updated",
      "rate_limits": {
        "weekly_remaining_percent": 45
      }
    }
    """.data(using: .utf8)!

    let result = try HookBridge.apply(
        input: input,
        fallbackName: "account/rateLimits/updated",
        store: store,
        now: now.addingTimeInterval(1)
    )
    let snapshot = store.read()

    try expectEqual(result.recordedProject, false, "quota-only event without workspace should not record a project")
    try expectEqual(snapshot.quota?.weeklyRemainingPercent, 45, "quota-only event should update weekly quota")
}

func appServerRateLimitsResponse(
    rateLimitsByLimitId: String? = nil,
    rateLimits: String? = nil
) -> Data {
    let byLimitID = rateLimitsByLimitId ?? "null"
    let topLevel = rateLimits ?? "null"
    return """
    {
      "rateLimits": \(topLevel),
      "rateLimitsByLimitId": \(byLimitID)
    }
    """.data(using: .utf8)!
}

func appServerSnapshot(
    limitID: String = "codex",
    limitName: String = "Codex",
    primaryUsed: Double? = nil,
    primaryDuration: Int? = nil,
    secondaryUsed: Double? = nil,
    secondaryDuration: Int? = nil,
    individualRemaining: Int? = nil
) -> String {
    func window(_ used: Double?, _ duration: Int?) -> String {
        guard let used else { return "null" }
        let durationText = duration.map(String.init) ?? "null"
        return #"{"usedPercent": \#(used), "windowDurationMins": \#(durationText), "resetsAt": 1781189000}"#
    }

    let individual = individualRemaining.map { #"{"limit":"100","used":"1","remainingPercent":\#($0),"resetsAt":1781189000}"# } ?? "null"
    return """
    {
      "limitId": "\(limitID)",
      "limitName": "\(limitName)",
      "primary": \(window(primaryUsed, primaryDuration)),
      "secondary": \(window(secondaryUsed, secondaryDuration)),
      "credits": null,
      "individualLimit": \(individual),
      "planType": null,
      "rateLimitReachedType": null
    }
    """
}

func testAppServerQuotaMapperReadsCodexLimitByExactDurations() throws {
    let codex = appServerSnapshot(primaryUsed: 28, primaryDuration: 300, secondaryUsed: 52, secondaryDuration: 10_080)
    let fallback = appServerSnapshot(primaryUsed: 80, primaryDuration: 300, secondaryUsed: 90, secondaryDuration: 10_080)
    let data = appServerRateLimitsResponse(
        rateLimitsByLimitId: #"{"other": \#(fallback), "codex": \#(codex)}"#,
        rateLimits: fallback
    )

    let quota = try CodexAppServerQuotaMapper.quotaValues(from: data)

    try expectEqual(quota.fiveHourRemainingPercent, Optional(72), "mapper should read the Codex 5-hour window")
    try expectEqual(quota.weeklyRemainingPercent, Optional(48), "mapper should prefer codex weekly window")
    try expectEqual(quota.primaryWindow, .fiveHour, "mapper should preserve the official primary window")
}

func testRemainingCreditDisplay() throws {
    let now = Date()
    var quota = QuotaSnapshot(weeklyRemainingPercent: 0, weeklyResetsAt: now.addingTimeInterval(3600),
        creditBalance: 61_066.9, source: "codex-session-rate-limits", limitID: "codex", updatedAt: now)
    try expectEqual(quota.remainingCreditText(now: now), "61,066", "credits should use grouped whole units without overstating balance")
    let report = TeamQuotaReport.from(snapshot: StateSnapshot(updatedAt: now, quota: quota))
    try expectEqual(report?.creditBalance, 61_066.9, "official credits should reach team reports")
    let encoded = try JSONEncoder().encode(report!)
    try expectEqual(try JSONDecoder().decode(TeamQuotaReport.self, from: encoded).creditBalance, 61_066.9, "credit balance must survive the team API contract")
    let stale = StateSnapshot(updatedAt: now, quota: QuotaSnapshot(weeklyRemainingPercent: 0,
        weeklyResetsAt: now.addingTimeInterval(3600), creditBalance: 100,
        source: "codex-app-server", limitID: "codex", updatedAt: now.addingTimeInterval(-901)))
    try expectEqual(TeamQuotaReport.from(snapshot: stale)?.creditBalance, nil, "expired credits must not be uploaded as current")
    quota.weeklyRemainingPercent = 1
    try expectEqual(quota.remainingCreditText(now: now), nil, "available weekly quota keeps percentage display")
    quota.weeklyRemainingPercent = 0
    try expectEqual(quota.remainingCreditText(now: now.addingTimeInterval(901)), nil, "stale balance must not appear current")
    quota.creditBalance = nil
    try expectEqual(quota.remainingCreditText(now: now), nil, "missing balance must stay unknown")
    quota.creditBalance = 0
    try expectEqual(quota.remainingCreditText(now: now), nil, "empty credits must not claim active credit use")
    quota.creditBalance = 100
    quota.weeklyResetsAt = now
    try expectEqual(quota.remainingCreditText(now: now), nil, "reset weekly quota must stop credit display")
}

func testUnifiedLocalAndSyncedCreditPresentation() throws {
    let now = Date(timeIntervalSince1970: 1_793_722_000)
    let reset = now.addingTimeInterval(3600)
    var synced = TeamQuotaReport(weeklyRemainingPercent: 0, weeklyResetsAt: reset,
        creditBalance: 60_564.9, creditUpdatedAt: now.addingTimeInterval(-100),
        updatedAt: now, source: "codex-app-server", limitID: "codex")
    try expectEqual(QuotaCreditPresentation.text(local: nil, synced: synced, now: now), "60,564", "popover and status title must use fresh synced credits when a Mac lacks local credits")
    let encoded = try JSONEncoder().encode(synced)
    synced = try JSONDecoder().decode(TeamQuotaReport.self, from: encoded)
    try expectEqual(QuotaCreditPresentation.text(local: nil, synced: synced, now: now), "60,564", "API credit observation time must survive decoding")
    try expectEqual(QuotaCreditPresentation.text(local: nil, synced: synced, now: now.addingTimeInterval(801)), nil, "a recent parent quota cannot extend an old credit observation")
    let local = QuotaSnapshot(weeklyRemainingPercent: 0, weeklyResetsAt: reset, creditBalance: 60_000,
        source: "codex-app-server", limitID: "codex", updatedAt: now)
    try expectEqual(QuotaCreditPresentation.text(local: local, synced: synced, now: now), "60,000", "newer valid local credit wins")
    synced.creditBalance = 0
    synced.creditUpdatedAt = synced.updatedAt
    try expectEqual(QuotaCreditPresentation.text(local: nil, synced: synced, now: now), nil, "confirmed empty credits must never show a positive balance")
    try expectEqual(QuotaCreditPresentation.text(local: local, synced: synced, now: now), nil, "an equally recent confirmed zero must override a positive balance")
    synced.weeklyRemainingPercent = 1
    try expectEqual(QuotaCreditPresentation.text(local: local, synced: synced, now: now), nil, "available weekly quota keeps percentage mode")
    synced.weeklyRemainingPercent = 0
    synced.weeklyResetsAt = "2026-11-05T00:00:00.000Z"
    try expectEqual(QuotaCreditPresentation.text(local: local, synced: synced, now: now), nil, "a different weekly reset must not reuse local credits")
}

func testSessionCreditCollection() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_787_389_000)
    let file = sessions.appendingPathComponent("credits.jsonl")
    let state = root.appendingPathComponent("state.json")
    let row = #"{"timestamp":"2026-08-22T06:30:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":100,"window_minutes":10080,"resets_at":1787561781},"credits":{"has_credits":true,"unlimited":false,"balance":"61066.9"}}}}"#
    try (row + "\n").write(to: file, atomically: true, encoding: .utf8)
    let collector = CodexSessionQuotaCollector(stateURL: state)
    let first = collector.collect(codexHome: root, now: now)
    try expectEqual(first?.creditBalance, 61_066.9, "official session credits should decode numeric strings")
    let cached = collector.collect(codexHome: root, now: now)
    try expectEqual(cached?.creditBalance, first?.creditBalance, "incremental cache must retain credits")
    let store = StateStore(stateURL: root.appendingPathComponent("snapshot.json"))
    _ = try store.updateQuota(weeklyPercent: 0, weeklyResetsAt: first?.weeklyResetsAt,
        creditBalance: first?.creditBalance, source: "codex-session-rate-limits", limitID: "codex", now: now)
    try expectEqual(store.read().quota?.remainingCreditText(now: now), "61,066", "state persistence should retain displayable credits")
    try (row.replacingOccurrences(of: "used_percent\":100", with: "used_percent\":99.6") + "\n").write(to: file, atomically: true, encoding: .utf8)
    let fractional = CodexSessionQuotaCollector(stateURL: root.appendingPathComponent("fractional.json")).collect(codexHome: root, now: now)
    try expectEqual(fractional?.creditBalance, nil, "rounded zero percent is not proof of exhaustion")
}

func testSessionQuotaCollectorUsesNewestCodexRateLimitEvent() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-session-quota-tests-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions/2026/08/22", isDirectory: true)
    let archived = root.appendingPathComponent("archived_sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let older = #"{"timestamp":"2026-08-22T06:20:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":63,"window_minutes":10080,"resets_at":1787561781}}}}"#
    let newer = #"{"timestamp":"2026-08-22T06:30:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":40,"window_minutes":300,"resets_at":1787390000},"secondary":{"used_percent":72,"window_minutes":10080,"resets_at":1787561781}}}}"#
    try Data((older + "\n").utf8).write(to: sessions.appendingPathComponent("rollout-old.jsonl"))
    try Data((newer + "\n").utf8).write(to: archived.appendingPathComponent("rollout-new.jsonl"))

    let observation = CodexSessionQuotaCollector(
        stateURL: root.appendingPathComponent("quota-state.json")
    ).collect(
        codexHome: root,
        now: Date(timeIntervalSince1970: 1_787_389_000),
        fileMaxAge: 86_400
    )

    try expectEqual(observation?.weeklyRemainingPercent, 28, "session quota should match newest Codex weekly remaining value")
    try expectEqual(observation?.weeklyResetsAt, Date(timeIntervalSince1970: 1_787_561_781), "session quota should keep reset time")
}

func testSessionQuotaCollectorIgnoresSparkRateLimitEvent() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-session-spark-quota-tests-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let codex = #"{"timestamp":"2026-08-22T06:20:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":78,"window_minutes":10080,"resets_at":1787561781}}}}"#
    let spark = #"{"timestamp":"2026-08-22T06:30:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex_bengalfox","limit_name":"GPT-5.3-Codex-Spark","primary":{"used_percent":0,"window_minutes":300,"resets_at":1787390000},"secondary":{"used_percent":0,"window_minutes":10080,"resets_at":1788011074}}}}"#
    try Data((codex + "\n" + spark + "\n").utf8).write(to: sessions.appendingPathComponent("rollout-mixed.jsonl"))

    let observation = CodexSessionQuotaCollector(
        stateURL: root.appendingPathComponent("quota-state.json")
    ).collect(
        codexHome: root,
        now: Date(timeIntervalSince1970: 1_787_389_000),
        fileMaxAge: 86_400
    )

    try expectEqual(observation?.weeklyRemainingPercent, 22, "Spark's independent 100% bucket must not replace the Codex weekly quota")
    try expectEqual(observation?.weeklyResetsAt, Date(timeIntervalSince1970: 1_787_561_781), "collector should retain the Codex reset window")
}

func testSessionQuotaCollectorRepairsNewerSparkContamination() throws {
    let now = Date(timeIntervalSince1970: 1_787_389_000)
    let observation = CodexSessionQuotaObservation(
        weeklyRemainingPercent: 22,
        weeklyResetsAt: Date(timeIntervalSince1970: 1_787_561_781),
        observedAt: now.addingTimeInterval(-60)
    )
    let contaminated = QuotaSnapshot(
        weeklyRemainingPercent: 100,
        weeklyResetsAt: Date(timeIntervalSince1970: 1_788_011_074),
        source: "team-ranking",
        updatedAt: now
    )

    try expectEqual(
        CodexSessionQuotaCollector.shouldApply(observation, over: contaminated, now: now),
        true,
        "a fresh exact Codex observation should repair a newer Spark weekly window"
    )
}

func testSessionQuotaCollectorReplacesFreshUnverifiedCache() throws {
    let now = Date(timeIntervalSince1970: 1_787_389_000)
    let observation = CodexSessionQuotaObservation(
        weeklyRemainingPercent: 37,
        weeklyResetsAt: Date(timeIntervalSince1970: 1_787_561_781),
        observedAt: now.addingTimeInterval(-60)
    )
    let unverified = QuotaSnapshot(
        weeklyRemainingPercent: 89,
        weeklyResetsAt: Date(timeIntervalSince1970: 1_788_011_074),
        source: "legacy",
        updatedAt: now
    )

    try expectEqual(
        CodexSessionQuotaCollector.shouldApply(observation, over: unverified, now: now),
        true,
        "a fresh exact Codex observation should replace any newer cache without a verified limit id"
    )
}

func testSessionQuotaCollectorAcceptsFiveHourOnlyEvent() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-session-legacy-window-tests-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let event = #"{"timestamp":"2026-08-22T06:30:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":0,"window_minutes":300,"resets_at":1787390000}}}}"#
    try Data((event + "\n").utf8).write(to: sessions.appendingPathComponent("rollout-legacy-window.jsonl"))

    let observation = CodexSessionQuotaCollector(
        stateURL: root.appendingPathComponent("quota-state.json")
    ).collect(
        codexHome: root,
        now: Date(timeIntervalSince1970: 1_787_389_000),
        fileMaxAge: 86_400
    )

    try expectEqual(observation?.fiveHourRemainingPercent, 100, "a 300-minute Codex window should be reported as 5-hour quota")
    try expectEqual(observation?.weeklyRemainingPercent, nil, "a 5-hour-only event must not invent a weekly value")
    try expectEqual(observation?.primaryWindow, .fiveHour, "the 5-hour-only window should remain primary")
}

func testSessionQuotaCollectorPersistsOffsetsAndHandlesArchiveAndTruncation() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-session-incremental-tests-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions/2026/08/25", isDirectory: true)
    let archived = root.appendingPathComponent("archived_sessions", isDirectory: true)
    let stateURL = root.appendingPathComponent("state/session-quota.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func event(_ timestamp: String, used: Int) -> String {
        #"{"timestamp":"\#(timestamp)","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":\#(used),"window_minutes":10080,"resets_at":1788163200}}}}"#
    }

    let formatter = ISO8601DateFormatter()
    let now = formatter.date(from: "2026-08-25T10:00:00Z")!
    let filename = "rollout-2026-08-25T18-00-00-aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl"
    var file = sessions.appendingPathComponent(filename)
    try (event("2026-08-25T09:59:00.000Z", used: 30) + "\n").write(
        to: file, atomically: true, encoding: .utf8
    )
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    let collector = CodexSessionQuotaCollector(stateURL: stateURL)

    let first = collector.collect(codexHome: root, now: now, fileMaxAge: 86_400)
    try expectEqual(first?.weeklyRemainingPercent, 70, "initial quota scan should baseline the recent tail")
    let firstInode = try FileManager.default.attributesOfItem(atPath: stateURL.path)[.systemFileNumber] as? NSNumber
    let unchanged = collector.collect(codexHome: root, now: now.addingTimeInterval(30), fileMaxAge: 86_400)
    let unchangedInode = try FileManager.default.attributesOfItem(atPath: stateURL.path)[.systemFileNumber] as? NSNumber
    try expectEqual(unchanged?.weeklyRemainingPercent, 70, "unchanged files should reuse the persisted latest quota")
    try expectEqual(unchangedInode, firstInode, "unchanged quota files must not rewrite the atomic cursor state")

    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((event("2026-08-25T10:01:00.000Z", used: 40) + "\n").utf8))
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: file.path)
    let appended = collector.collect(codexHome: root, now: now.addingTimeInterval(60), fileMaxAge: 86_400)
    try expectEqual(appended?.weeklyRemainingPercent, 60, "appended quota bytes should advance the saved offset")

    let moved = archived.appendingPathComponent(filename)
    try FileManager.default.moveItem(at: file, to: moved)
    file = moved
    let movedResult = collector.collect(codexHome: root, now: now.addingTimeInterval(120), fileMaxAge: 86_400)
    try expectEqual(movedResult?.weeklyRemainingPercent, 60, "archiving a rollout must preserve its stable cursor")
    try expect(try String(contentsOf: stateURL, encoding: .utf8).contains("archived_sessions"), "archive moves should update only the persisted path")

    try (event("2026-08-25T10:03:00.000Z", used: 50) + "\n").write(
        to: file, atomically: true, encoding: .utf8
    )
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(180)], ofItemAtPath: file.path)
    let truncated = collector.collect(codexHome: root, now: now.addingTimeInterval(180), fileMaxAge: 86_400)
    try expectEqual(truncated?.weeklyRemainingPercent, 50, "truncated or replaced files should rebaseline only that file tail")
}

func testSessionQuotaCollectorRejectsFutureObservationFreshness() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-session-future-tests-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions", isDirectory: true)
    let stateURL = root.appendingPathComponent("quota-state.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-future.jsonl")
    let rows = [
        #"{"timestamp":"2026-08-25T09:59:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":35,"window_minutes":10080,"resets_at":1788163200}}}}"#,
        #"{"timestamp":"2026-08-25T10:10:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":5,"window_minutes":10080,"resets_at":1788163200}}}}"#,
    ].joined(separator: "\n") + "\n"
    try rows.write(to: file, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-08-25T10:00:00Z")!
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)

    let observation = CodexSessionQuotaCollector(stateURL: stateURL).collect(
        codexHome: root,
        now: now,
        fileMaxAge: 86_400
    )
    try expectEqual(observation?.weeklyRemainingPercent, 65, "a future-dated quota must not replace the newest plausible observation")
    let future = CodexSessionQuotaObservation(
        weeklyRemainingPercent: 95,
        weeklyResetsAt: nil,
        observedAt: now.addingTimeInterval(61)
    )
    try expect(!CodexSessionQuotaCollector.isFresh(future, now: now), "a future event beyond clock tolerance must not suppress app-server fallback")
    let tolerated = CodexSessionQuotaObservation(
        weeklyRemainingPercent: 65,
        weeklyResetsAt: nil,
        observedAt: now.addingTimeInterval(30)
    )
    try expect(CodexSessionQuotaCollector.isFresh(tolerated, now: now), "minor clock skew should remain usable")
}

func testSessionActivityDeltaRequiresAcknowledgementAndDailyFull() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("session-activity-delta-tests-\(UUID().uuidString)", isDirectory: true)
    let stateURL = root.appendingPathComponent("state.json")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TeamSessionActivityDeltaStore(stateURL: stateURL)
    let formatter = ISO8601DateFormatter()
    let now = formatter.date(from: "2026-08-25T02:00:00Z")!
    let first = TeamSessionActivity(
        sessionId: "session-a",
        day: "2026-08-25",
        startedAt: "2026-08-25T01:00:00.000Z",
        updatedAt: "2026-08-25T01:30:00.000Z"
    )
    let second = TeamSessionActivity(
        sessionId: "session-b",
        day: "2026-08-25",
        startedAt: "2026-08-25T01:10:00.000Z",
        updatedAt: "2026-08-25T01:40:00.000Z"
    )

    let initial = store.prepare(current: [first, second], days: 45, now: now)
    try expectEqual(initial.mode, "full", "the first upload of a local day should be a full snapshot")
    try expectEqual(initial.cutoffDay, "2026-07-11", "the session cutoff should use the domestic calendar")
    try expectEqual(store.prepare(current: [first, second], days: 45, now: now).mode, "full", "a failed full upload must remain pending")
    store.acknowledge(initial)

    let unchanged = store.prepare(current: [first, second], days: 45, now: now.addingTimeInterval(60))
    try expectEqual(unchanged.mode, "delta_v1", "acknowledged snapshots should switch to the delta protocol")
    try expect(unchanged.activities.isEmpty, "unchanged sessions should not be uploaded again")
    let compatibilityFull = store.prepare(
        current: [first, second],
        days: 45,
        now: now.addingTimeInterval(90),
        forceFull: true
    )
    try expectEqual(compatibilityFull.mode, "full", "missing server capability must fail closed to a full snapshot")
    try expectEqual(compatibilityFull.activities.count, 2, "compatibility full mode must include every retained session")
    var updated = first
    updated.updatedAt = "2026-08-25T02:01:00.000Z"
    let delta = store.prepare(current: [updated, second], days: 45, now: now.addingTimeInterval(120))
    try expectEqual(delta.activities.map(\.sessionId), ["session-a"], "only changed session metadata should be included")
    try expectEqual(
        store.prepare(current: [updated, second], days: 45, now: now.addingTimeInterval(180)).activities.map(\.sessionId),
        ["session-a"],
        "an unacknowledged delta must be retried after a network failure"
    )
    store.acknowledge(delta)
    try expect(store.prepare(current: [updated, second], days: 45, now: now.addingTimeInterval(240)).activities.isEmpty, "an acknowledged delta should leave no duplicate upload")

    let nextDay = now.addingTimeInterval(24 * 60 * 60)
    let daily = store.prepare(current: [updated, second], days: 45, now: nextDay)
    try expectEqual(daily.mode, "full", "the first successful sync attempt each domestic day should self-heal with a full snapshot")
    try expectEqual(daily.activities.count, 2, "daily full validation should include the retained snapshot")
}

func testTeamServerCapabilityRequiresExactDeltaProtocol() throws {
    let supported = try JSONDecoder().decode(
        TeamServerCapabilities.self,
        from: Data(#"{"status":"ok","sessionActivityProtocol":"delta_v1"}"#.utf8)
    )
    let missing = try JSONDecoder().decode(
        TeamServerCapabilities.self,
        from: Data(#"{"status":"ok"}"#.utf8)
    )
    let unknown = try JSONDecoder().decode(
        TeamServerCapabilities.self,
        from: Data(#"{"sessionActivityProtocol":"delta_v2"}"#.utf8)
    )
    try expect(supported.supportsSessionActivityDelta, "the exact negotiated delta_v1 capability should enable deltas")
    try expect(!missing.supportsSessionActivityDelta, "an older health response must keep full uploads")
    try expect(!unknown.supportsSessionActivityDelta, "an unknown future protocol must not be guessed compatible")

    let legacyResult = try JSONDecoder().decode(
        TeamUsageSyncResult.self,
        from: Data(#"{"status":"ok","accepted":1,"total":1}"#.utf8)
    )
    try expectEqual(legacyResult.sessionActivityModeAccepted, nil, "a legacy response must not acknowledge a local delta cursor")
    try expectEqual(legacyResult.sessionActivityDurable, nil, "a legacy response cannot prove that a delta was durably saved")
    let volatileResult = try JSONDecoder().decode(
        TeamUsageSyncResult.self,
        from: Data(#"{"status":"ok","accepted":1,"total":1,"sessionActivityModeAccepted":"delta_v1","sessionActivityDurable":false}"#.utf8)
    )
    try expectEqual(volatileResult.sessionActivityDurable, false, "an explicitly volatile response must leave the delta pending")
    let acceptedResult = try JSONDecoder().decode(
        TeamUsageSyncResult.self,
        from: Data(#"{"status":"ok","accepted":1,"total":1,"sessionActivityModeAccepted":"delta_v1","sessionActivityDurable":true}"#.utf8)
    )
    try expectEqual(acceptedResult.sessionActivityModeAccepted, "delta_v1", "the server must explicitly echo the accepted activity mode")
    try expectEqual(acceptedResult.sessionActivityDurable, true, "the server must explicitly confirm durable persistence before cursor acknowledgement")
}

func testCollectorsCanReuseOneSessionFileIndexSnapshot() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("shared-session-index-tests-\(UUID().uuidString)", isDirectory: true)
    let sessions = root.appendingPathComponent("sessions/2026/08/25", isDirectory: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = ISO8601DateFormatter().date(from: "2026-08-25T03:00:00Z")!
    let first = sessions.appendingPathComponent("rollout-2026-08-25T10-00-00-11111111-1111-1111-1111-111111111111.jsonl")
    try "{}\n".write(to: first, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: first.path)
    let shared = CodexSessionFileIndex(codexHome: root)
    let second = sessions.appendingPathComponent("rollout-2026-08-25T10-30-00-22222222-2222-2222-2222-222222222222.jsonl")
    try "{}\n".write(to: second, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: second.path)

    let counter = CodexSessionFileCounter()
    let sharedResult = counter.collect(codexHome: root, sessionFileIndex: shared, days: 7, now: now)
    let freshResult = counter.collect(codexHome: root, days: 7, now: now)
    try expectEqual(sharedResult.count, 1, "all collectors should observe the caller-owned immutable metadata snapshot")
    try expectEqual(freshResult.count, 2, "the compatibility overload should still build a fresh standalone index")
}

func testAppServerQuotaMapperFallsBackToTopLevelRateLimits() throws {
    let topLevel = appServerSnapshot(primaryUsed: 39, primaryDuration: 300, secondaryUsed: 65, secondaryDuration: 10_080)
    let data = appServerRateLimitsResponse(rateLimits: topLevel)

    let quota = try CodexAppServerQuotaMapper.quotaValues(from: data)

    try expectEqual(quota.weeklyRemainingPercent, Optional(35), "mapper should read top-level weekly window")
}

func testAppServerQuotaMapperRejectsSparkFallback() throws {
    let spark = appServerSnapshot(
        limitID: "codex_bengalfox",
        limitName: "GPT-5.3-Codex-Spark",
        primaryUsed: 0,
        primaryDuration: 300,
        secondaryUsed: 0,
        secondaryDuration: 10_080
    )
    let data = appServerRateLimitsResponse(
        rateLimitsByLimitId: #"{"codex_bengalfox": \#(spark)}"#,
        rateLimits: spark
    )

    do {
        _ = try CodexAppServerQuotaMapper.quotaValues(from: data)
        throw TestFailure(description: "Spark must never be accepted as the primary Codex weekly quota")
    } catch CodexAppServerQuotaError.missingQuota {
        // Expected: wait for an exact Codex bucket instead of publishing 100%.
    }
}

func testAppServerQuotaMapperClampsRemainingPercent() throws {
    let codex = appServerSnapshot(primaryUsed: -20, primaryDuration: 300, secondaryUsed: 125, secondaryDuration: 10_080)
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)

    let quota = try CodexAppServerQuotaMapper.quotaValues(from: data)

    try expectEqual(quota.weeklyRemainingPercent, Optional(0), "mapper should clamp remaining below 0")
}

func testAppServerQuotaMapperReadsResetTimes() throws {
    let codex = appServerSnapshot(primaryUsed: 100, primaryDuration: 300, secondaryUsed: 100, secondaryDuration: 10_080)
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)

    let quota = try CodexAppServerQuotaMapper.quotaValues(from: data)

    try expectEqual(quota.weeklyRemainingPercent, Optional(0), "mapper should read exhausted weekly quota")
    try expectEqual(quota.weeklyResetsAt, Date(timeIntervalSince1970: 1_781_189_000), "mapper should read weekly reset date")
}

func testAppServerQuotaMapperAllowsWeeklyOnlyWindow() throws {
    let codex = appServerSnapshot(
        primaryUsed: nil,
        primaryDuration: nil,
        secondaryUsed: 55,
        secondaryDuration: 10_080
    )
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)

    let quota = try CodexAppServerQuotaMapper.quotaValues(from: data)

    try expectEqual(quota.weeklyRemainingPercent, Optional(45), "mapper should read weekly percent when weekly-only window is present")
    try expectEqual(quota.primaryWindow, .weekly, "a weekly-only response should use the weekly window as primary")
}

func testAppServerQuotaMapperAllowsFiveHourOnlyWindow() throws {
    let codex = appServerSnapshot(
        primaryUsed: 18,
        primaryDuration: 300,
        secondaryUsed: nil,
        secondaryDuration: nil
    )
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)

    let quota = try CodexAppServerQuotaMapper.quotaValues(from: data)

    try expectEqual(quota.fiveHourRemainingPercent, Optional(82), "mapper should read a 5-hour-only allowance")
    try expectEqual(quota.weeklyRemainingPercent, nil, "a 5-hour-only response must not invent a weekly value")
    try expectEqual(quota.primaryWindow, .fiveHour, "a 5-hour-only response should use the 5-hour window as primary")
}

func testAppServerQuotaMapperRejectsWindowsWithoutWeeklyDuration() throws {
    let codex = appServerSnapshot(primaryUsed: 30, primaryDuration: nil, secondaryUsed: 55, secondaryDuration: nil)
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)

    do {
        _ = try CodexAppServerQuotaMapper.quotaValues(from: data)
        throw TestFailure(description: "mapper should reject windows without an explicit supported duration")
    } catch let error as CodexAppServerQuotaError {
        try expect(error.summaryKey == "missingQuota", "mapper should report missing Codex quota")
    }
}

func testAppServerQuotaMapperIgnoresIndividualLimitRemainingPercent() throws {
    let codex = appServerSnapshot(primaryUsed: 28, primaryDuration: 300, secondaryUsed: 52, secondaryDuration: 10_080, individualRemaining: 3)
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)

    let quota = try CodexAppServerQuotaMapper.quotaValues(from: data)

    try expectEqual(quota.weeklyRemainingPercent, Optional(48), "mapper should not use individual limit for weekly quota")
}

func testAppServerJSONRPCLineCodecBuildsRequest() throws {
    let request = try CodexAppServerJSONRPCLineCodec.encodeRequest(id: 2, method: "account/rateLimits/read")
    let text = String(data: request, encoding: .utf8) ?? ""
    let messages = try CodexAppServerJSONRPCLineCodec.decodeMessages(from: request)
    let body = try JSONSerialization.jsonObject(with: messages[0]) as? [String: Any]

    try expect(text.hasSuffix("\n"), "line codec should terminate each JSON-RPC message with newline")
    try expectEqual(body?["id"] as? Int, 2, "line codec should include request id")
    try expectEqual(body?["method"] as? String, "account/rateLimits/read", "line codec should include method")
}

func testAppServerJSONRPCLineCodecDecodesMessagesAndFindsTargetResponse() throws {
    let notification = try CodexAppServerJSONRPCLineCodec.encodeMessage([
        "method": "remoteControl/status/changed",
        "params": ["status": "disabled"]
    ])
    let response = try CodexAppServerJSONRPCLineCodec.encodeMessage([
        "id": 2,
        "result": [
            "rateLimits": NSNull(),
            "rateLimitsByLimitId": [
                "codex": [
                    "limitId": "codex",
                    "limitName": NSNull(),
                    "primary": ["usedPercent": 30, "windowDurationMins": 300, "resetsAt": 1781268457],
                    "secondary": ["usedPercent": 5, "windowDurationMins": 10_080, "resetsAt": 1781855629],
                    "credits": NSNull(),
                    "individualLimit": NSNull(),
                    "planType": "plus",
                    "rateLimitReachedType": NSNull()
                ]
            ]
        ]
    ])

    let unicode = try CodexAppServerJSONRPCLineCodec.encodeMessage(["id": 3, "result": ["title": "检查项目情况"]])
    for split in 1..<unicode.count {
        var pending = Data(unicode.prefix(split))
        let complete = CodexAppServerJSONRPCLineCodec.completeLinePrefix(from: pending)
        try expectEqual(complete.count, 0, "partial pipe reads must wait for newline, including split UTF-8 characters")
        pending.append(unicode.dropFirst(split))
        let frames = try CodexAppServerJSONRPCLineCodec.decodeMessages(from: CodexAppServerJSONRPCLineCodec.completeLinePrefix(from: pending))
        let result = try CodexAppServerJSONRPCLineCodec.resultData(forID: 3, in: frames)
        let object = try JSONSerialization.jsonObject(with: result) as! [String: String]
        try expectEqual(object["title"], "检查项目情况", "every byte boundary must preserve Chinese titles")
    }
    let messages = try CodexAppServerJSONRPCLineCodec.decodeMessages(from: notification + response)
    let target = try CodexAppServerJSONRPCLineCodec.resultData(forID: 2, in: messages)
    let quota = try CodexAppServerQuotaMapper.quotaValues(from: target)

    try expectEqual(messages.count, 2, "line codec should decode each newline-delimited JSON message")
    try expectEqual(quota.weeklyRemainingPercent, Optional(95), "line codec should select target response result")
    try expectEqual(quota.planType, Optional("plus"), "line codec should keep the official membership plan")
}

struct FakeAppServerTransport: CodexAppServerTransport {
    var result: Result<Data, Error>

    func readRateLimits() throws -> Data {
        try result.get()
    }
}

func testAppServerCreditBalanceReachesDisplay() throws {
    let now = Date(timeIntervalSince1970: 1_787_389_000)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let row = #"{"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":100,"windowDurationMins":10080,"resetsAt":1787561781},"credits":{"hasCredits":true,"unlimited":false,"balance":"61066.9"}},"codex_other":{"limitId":"codex_other","credits":{"hasCredits":true,"unlimited":false,"balance":"999999"}}}}"#
    let store = StateStore(stateURL: root.appendingPathComponent("state.json"))
    let transport = FakeAppServerTransport(result: .success(Data(row.utf8)))
    let snapshot = try CodexAppServerQuotaCollector(transport: transport).fetchAndUpdate(store: store, now: now)
    try expectEqual(snapshot.quota?.source, "codex-app-server", "fixture must exercise MacBook's official source")
    try expectEqual(store.read().quota?.remainingCreditText(now: now), "61,066", "official API credits must survive mapping and persistence into display")
    for (old, new) in [("usedPercent\":100", "usedPercent\":99.6"),
                       ("hasCredits\":true", "hasCredits\":false"),
                       ("unlimited\":false", "unlimited\":true"),
                       ("balance\":\"61066.9\"", "balance\":null"),
                       ("balance\":\"61066.9\"", "balance\":\"invalid\"") ] {
        let quota = try CodexAppServerQuotaMapper.quotaValues(from: Data(row.replacingOccurrences(of: old, with: new).utf8))
        try expectEqual(quota.creditBalance, nil, "invalid, unlimited or unexhausted credits must not become usable balance")
    }
}

func testAppServerQuotaCollectorUsesTransportFixture() throws {
    let codex = appServerSnapshot(primaryUsed: 28, primaryDuration: 300, secondaryUsed: 52, secondaryDuration: 10_080)
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)
    let collector = CodexAppServerQuotaCollector(transport: FakeAppServerTransport(result: .success(data)))

    let quota = try collector.fetchQuota()

    try expectEqual(quota.weeklyRemainingPercent, Optional(48), "collector should return mapped weekly quota")
}

func testAppServerQuotaCollectorPropagatesMissingQuotaWithoutClearingStore() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("codex-light-mxp-app-server-failure-tests-\(UUID().uuidString)", isDirectory: true)
    let store = StateStore(stateURL: directory.appendingPathComponent("state.json"))
    _ = try store.updateQuota(
        weeklyPercent: 34,
        source: "previous",
        now: Date(timeIntervalSince1970: 10_000)
    )
    let collector = CodexAppServerQuotaCollector(transport: FakeAppServerTransport(result: .success(appServerRateLimitsResponse())))

    do {
        _ = try collector.fetchAndUpdate(store: store, now: Date(timeIntervalSince1970: 10_001))
        throw TestFailure(description: "collector should fail when app-server quota is missing")
    } catch CodexAppServerQuotaError.retryExhausted(let attempts, let lastError) {
        try expectEqual(attempts, 3, "missing quota should be retried before failing")
        try expectEqual(lastError.description, CodexAppServerQuotaError.missingQuota.description, "retry error should preserve missing quota final cause")
    }

    let snapshot = store.read()
    try expectEqual(snapshot.quota?.weeklyRemainingPercent, 34, "failed app-server fetch should keep previous weekly quota")
    try expectEqual(snapshot.quota?.source, "previous", "failed app-server fetch should keep previous quota source")
}

func testAppServerQuotaErrorsDescribeSpecificTimeouts() throws {
    try expectEqual(
        CodexAppServerQuotaError.initializeTimedOut(timeout: 50).description,
        "initialize timed out after 50s",
        "initialize timeout should name phase and duration"
    )
    try expectEqual(
        CodexAppServerQuotaError.rateLimitsTimedOut(timeout: 20).description,
        "rate limits read timed out after 20s",
        "rate limits timeout should name phase and duration"
    )
    try expectEqual(
        CodexAppServerQuotaError.retryExhausted(attempts: 3, lastError: .initializeTimedOut(timeout: 50)).description,
        "App-server quota failed after 3 attempts: initialize timed out after 50s",
        "retry exhausted error should include attempts and final cause"
    )
}

func testAppServerBinaryDiscoveryFindsBundledChatGPTCodex() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-binary-discovery-tests-\(UUID().uuidString)", isDirectory: true)
    let home = root.appendingPathComponent("home", isDirectory: true)
    let applications = root.appendingPathComponent("Applications", isDirectory: true)
    let bundledCodex = applications.appendingPathComponent("ChatGPT.app/Contents/Resources/codex")
    try FileManager.default.createDirectory(at: bundledCodex.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: bundledCodex)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledCodex.path)
    defer { try? FileManager.default.removeItem(at: root) }

    let discovered = ProcessCodexAppServerTransport.defaultCodexBinary(
        home: home,
        environment: [:],
        applicationDirectories: [applications]
    )

    try expectEqual(discovered, bundledCodex.path, "GUI clients should find the Codex binary bundled inside ChatGPT.app")
}

func testQuotaDiagnosticContainsOnlyStatusCodeAndSource() throws {
    let diagnostic = TeamQuotaDiagnostic(
        status: "unavailable",
        checkedAt: Date(timeIntervalSince1970: 1_787_389_000),
        source: nil,
        errorCode: "retryExhausted:launchFailed"
    )
    let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(diagnostic)) as? [String: Any]

    try expectEqual(object?["status"] as? String, "unavailable", "quota diagnostic should include availability status")
    try expectEqual(object?["errorCode"] as? String, "retryExhausted:launchFailed", "quota diagnostic should include only a stable error code")
    try expectEqual(Set(object?.keys.map { $0 } ?? []), Set(["status", "checkedAt", "errorCode"]), "quota diagnostic must not include local paths or raw stderr")
}

final class SequencedAppServerTransport: CodexAppServerTransport {
    private var results: [Result<Data, Error>]
    private(set) var attempts = 0

    init(results: [Result<Data, Error>]) {
        self.results = results
    }

    func readRateLimits() throws -> Data {
        attempts += 1
        guard !results.isEmpty else {
            throw CodexAppServerQuotaError.missingQuota
        }
        return try results.removeFirst().get()
    }
}

func testAppServerQuotaCollectorRetriesTwiceAndSucceedsOnThirdAttempt() throws {
    let codex = appServerSnapshot(primaryUsed: 28, primaryDuration: 300, secondaryUsed: 52, secondaryDuration: 10_080)
    let data = appServerRateLimitsResponse(rateLimitsByLimitId: #"{"codex": \#(codex)}"#)
    let transport = SequencedAppServerTransport(results: [
        .failure(CodexAppServerQuotaError.initializeTimedOut(timeout: 50)),
        .failure(CodexAppServerQuotaError.rateLimitsTimedOut(timeout: 20)),
        .success(data)
    ])
    var sleeps: [TimeInterval] = []
    let collector = CodexAppServerQuotaCollector(
        transport: transport,
        retryPolicy: .init(retries: 2, backoffSeconds: [1, 3]),
        sleep: { sleeps.append($0) }
    )

    let quota = try collector.fetchQuota()

    try expectEqual(transport.attempts, 3, "collector should try once plus two retries")
    try expectEqual(sleeps, [1, 3], "collector should use planned retry backoff")
    try expectEqual(quota.weeklyRemainingPercent, Optional(48), "collector should return quota from successful retry")
}

func testAppServerQuotaCollectorFailsAfterThreeAttemptsAndPreservesQuota() throws {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("codex-light-mxp-app-server-retry-failure-tests-\(UUID().uuidString)", isDirectory: true)
    let store = StateStore(stateURL: directory.appendingPathComponent("state.json"))
    _ = try store.updateQuota(
        weeklyPercent: 34,
        source: "previous",
        now: Date(timeIntervalSince1970: 11_000)
    )
    let transport = SequencedAppServerTransport(results: [
        .failure(CodexAppServerQuotaError.initializeTimedOut(timeout: 50)),
        .failure(CodexAppServerQuotaError.initializeTimedOut(timeout: 50)),
        .failure(CodexAppServerQuotaError.initializeTimedOut(timeout: 50))
    ])
    let collector = CodexAppServerQuotaCollector(
        transport: transport,
        retryPolicy: .init(retries: 2, backoffSeconds: [1, 3]),
        sleep: { _ in }
    )

    do {
        _ = try collector.fetchAndUpdate(store: store, now: Date(timeIntervalSince1970: 11_001))
        throw TestFailure(description: "collector should fail after exhausting retries")
    } catch CodexAppServerQuotaError.retryExhausted(let attempts, let lastError) {
        try expectEqual(attempts, 3, "retry error should report total attempts")
        try expectEqual(lastError.description, "initialize timed out after 50s", "retry error should preserve final cause")
    }

    let snapshot = store.read()
    try expectEqual(transport.attempts, 3, "collector should stop after three attempts")
    try expectEqual(snapshot.quota?.weeklyRemainingPercent, 34, "failed retries should keep previous weekly quota")
    try expectEqual(snapshot.quota?.source, "previous", "failed retries should keep previous quota source")
}

func testQuotaRefreshCoordinatorPreventsConcurrentRefreshes() throws {
    let coordinator = QuotaRefreshCoordinator()

    try expectEqual(coordinator.beginRefresh(), true, "first refresh should start")
    try expectEqual(coordinator.beginRefresh(), false, "second refresh should be skipped while in flight")
    coordinator.endRefresh(success: true, now: Date(timeIntervalSince1970: 12_000))
    try expectEqual(coordinator.beginRefresh(), true, "refresh should start after previous one ends")
}

func testQuotaRefreshCoordinatorThrottlesRepeatedFailureLogs() throws {
    let coordinator = QuotaRefreshCoordinator(logThrottleSeconds: 600)
    let now = Date(timeIntervalSince1970: 12_000)

    let first = coordinator.failureLogLine(
        error: CodexAppServerQuotaError.initializeTimedOut(timeout: 50),
        now: now
    )
    let duplicate = coordinator.failureLogLine(
        error: CodexAppServerQuotaError.initializeTimedOut(timeout: 50),
        now: now.addingTimeInterval(60)
    )
    let different = coordinator.failureLogLine(
        error: CodexAppServerQuotaError.rateLimitsTimedOut(timeout: 20),
        now: now.addingTimeInterval(120)
    )
    coordinator.endRefresh(success: true, now: now.addingTimeInterval(180))
    let afterSuccess = coordinator.failureLogLine(
        error: CodexAppServerQuotaError.rateLimitsTimedOut(timeout: 20),
        now: now.addingTimeInterval(240)
    )

    try expectEqual(first != nil, true, "first failure should be logged")
    try expectEqual(duplicate == nil, true, "same failure should be throttled within 10 minutes")
    try expectEqual(different != nil, true, "different failure should bypass throttle")
    try expectEqual(afterSuccess != nil, true, "success should reset failure throttle")
}

func testQuotaRefreshCountdownUsesHoursBelowOneDay() throws {
    let now = Date(timeIntervalSince1970: 10_000)
    try expectEqual(
        QuotaDisplayFormatter.refreshCountdownText(until: now.addingTimeInterval(5 * 86_400 + 18 * 3_600), now: now),
        "5天后刷新",
        "refresh countdown should only show whole days at or above one day"
    )
    try expectEqual(
        QuotaDisplayFormatter.refreshCountdownText(until: now.addingTimeInterval(18 * 3_600), now: now),
        "18小时后刷新",
        "refresh countdown below one day should only show hours"
    )
    try expectEqual(
        QuotaDisplayFormatter.refreshCountdownText(until: now.addingTimeInterval(30), now: now),
        "1小时后刷新",
        "refresh countdown below one hour should round up to one hour"
    )
}

func testQuotaDisplayFormatterUsesNaturalChineseDate() throws {
    var components = DateComponents()
    components.calendar = Calendar(identifier: .gregorian)
    components.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)
    components.year = 2026
    components.month = 6
    components.day = 3
    components.hour = 9
    components.minute = 5

    let date = components.date!
    let text = QuotaDisplayFormatter.absoluteDateTimeText(date, timeZone: components.timeZone!)

    try expectEqual(text, "6月3日 09:05", "date text should not zero-pad month or day")
    let midnight = ISO8601DateFormatter().date(from: "2026-06-02T16:05:00Z")!
    try expectEqual(QuotaDisplayFormatter.weeklyResetText(midnight), "周三 00:05", "weekdays use Beijing time across UTC midnight")
}

func testTeamSyncParsesEnvironmentFile() throws {
    let values = TeamSyncConfiguration.parseEnvironmentFile("""
    WANHE_ENDPOINT="https://meet.example.com/api/usage"
    WANHE_USER_NAME='张璐'
    WANHE_COLLECT_DAYS=45
    # ignored
    """)
    try expectEqual(values["WANHE_ENDPOINT"], "https://meet.example.com/api/usage", "team sync should remove double quotes")
    try expectEqual(values["WANHE_USER_NAME"], "张璐", "team sync should remove single quotes")
    try expectEqual(values["WANHE_COLLECT_DAYS"], "45", "team sync should read plain values")
}

func testTeamDeviceUsesHardwareFamilyNames() throws {
    try expectEqual(TeamDeviceIdentity.friendlyProductName(for: "MacBookPro18,3"), "MacBook Pro", "MacBook Pro model should have a readable label")
    try expectEqual(TeamDeviceIdentity.friendlyProductName(for: "MacStudio1,1"), "Mac Studio", "Mac Studio model should have a readable label")
    try expectEqual(TeamDeviceIdentity.friendlyProductName(for: "Macmini9,1"), "Mac mini", "Mac mini model should have a readable label")
}

func testTeamUsageCollectorBuildsDailySessionDelta() throws {
    let configuration = TeamSyncConfiguration(
        endpoint: URL(string: "https://meet.example.com/api/usage")!,
        token: "test",
        userID: "lu",
        userName: "张璐",
        team: "万合创新局",
        role: "Codex 使用者",
        codexHome: URL(fileURLWithPath: "/tmp/codex")
    )
    let device = TeamDeviceIdentity(id: "mac-1", kind: "mac", name: "Mac Studio", modelIdentifier: "Mac14,13")
    let data = """
    {"type":"session_meta","payload":{"model":"gpt-5.6-sol"}}
    {"type":"event_msg","timestamp":"2026-08-21T01:00:00.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":80,"cached_input_tokens":20,"cache_write_input_tokens":0,"output_tokens":20,"reasoning_output_tokens":5,"total_tokens":100}}}}
    {"type":"event_msg","timestamp":"2026-08-21T02:00:00.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":120,"cached_input_tokens":30,"cache_write_input_tokens":0,"output_tokens":30,"reasoning_output_tokens":8,"total_tokens":150}}}}
    {"type":"event_msg","timestamp":"2026-08-21T15:59:00.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":145,"cached_input_tokens":35,"cache_write_input_tokens":0,"output_tokens":36,"reasoning_output_tokens":9,"total_tokens":180}}}}
    {"type":"event_msg","timestamp":"2026-08-21T16:01:00.000Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":175,"cached_input_tokens":40,"cache_write_input_tokens":0,"output_tokens":45,"reasoning_output_tokens":11,"total_tokens":220}}}}
    """.data(using: .utf8)!
    let sessions = CodexTeamUsageCollector().parseSessionData(
        data,
        sessionID: "session-1",
        configuration: configuration,
        device: device
    )
    try expectEqual(sessions.count, 2, "collector should split one session at Beijing midnight")
    try expectEqual(sessions.map(\.day), ["2026-08-21", "2026-08-22"], "collector should use Beijing calendar days")
    try expectEqual(sessions.map(\.utcDay), ["2026-08-21", "2026-08-21"], "collector should retain the matching official UTC bucket")
    try expectEqual(sessions.map(\.totalTokens), [180, 40], "collector should add cumulative deltas without double counting")
    try expectEqual(sessions.first?.model, "gpt-5.6-sol", "collector should preserve the session model")
    try expectEqual(sessions.first?.deviceId, "mac-1", "collector should use the hardware device id")
}

func testOneTimeUsageBackfillSelectsOnlyAugust25AndAcknowledges() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("one-time-usage-backfill-\(UUID().uuidString)", isDirectory: true)
    let marker = root.appendingPathComponent("backfill.done")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let template = try JSONDecoder().decode(TeamUsageSession.self, from: Data(#"""
    {
      "userId":"zlu","userName":"张璐","team":"万合创新局","role":"Codex 使用者","avatar":"张璐",
      "deviceId":"mac-1","sessionId":"session-1","day":"2026-08-25","utcDay":"2026-08-25",
      "model":"gpt-5.6-sol","inputTokens":80,"cachedInputTokens":20,"cacheWriteInputTokens":0,
      "outputTokens":20,"reasoningOutputTokens":5,"totalTokens":100,"updatedAt":"2026-08-25T15:59:00.000Z"
    }
    """#.utf8))
    var otherDay = template
    otherDay.day = "2026-08-24"
    let now = ISO8601DateFormatter().date(from: "2026-08-25T17:00:00Z")!
    let store = OneTimeUsageBackfillStore(markerURL: marker)
    try expectEqual(store.selectTargetDay(from: [otherDay, template], now: now), [template], "one-time recovery should upload only August 25")
    store.acknowledge(now: now)
    try expect(store.isAcknowledged, "a successful recovery upload should create its durable marker")
    try expect(store.selectTargetDay(from: [template], now: now).isEmpty, "an acknowledged recovery must not repeat in the two-minute heartbeat")
}

func testUpdaterProcessLockExcludesConcurrentChecks() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("updater-lock-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("update.lock")
    var first = try UpdaterProcessLock(url: url)
    try expect(first != nil, "first updater must own the lock")
    try expect(try UpdaterProcessLock(url: url) == nil, "a concurrent updater must not replace the same release")
    first = nil
    try expect(try UpdaterProcessLock(url: url) != nil, "lock must release on completion even though its file remains")
}

func testAdaptiveTeamSyncAndActivityMerge() throws {
    let now = ISO8601DateFormatter().date(from: "2026-09-29T04:00:00Z")!
    let recent = now.addingTimeInterval(-10)
    try expect(TeamSyncSchedule.shouldSync(now: now, lastSyncAt: nil, lastActivityAt: nil), "first sync must run")
    try expect(!TeamSyncSchedule.shouldSync(now: now, lastSyncAt: now.addingTimeInterval(-299), lastActivityAt: recent), "activity must not cause per-minute full scans")
    try expect(TeamSyncSchedule.shouldSync(now: now, lastSyncAt: now.addingTimeInterval(-300), lastActivityAt: recent), "active usage syncs every five minutes")
    try expect(!TeamSyncSchedule.shouldSync(now: now, lastSyncAt: now.addingTimeInterval(-899), lastActivityAt: nil), "idle devices defer collection")
    try expect(TeamSyncSchedule.shouldSync(now: now, lastSyncAt: now.addingTimeInterval(-900), lastActivityAt: nil), "idle devices still reconcile")
    try expect(TeamSyncSchedule.shouldSync(now: now, lastSyncAt: now.addingTimeInterval(-600), lastActivityAt: now.addingTimeInterval(-400)), "activity after last sync must be flushed even after work stops")
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    let midnight = ISO8601DateFormatter().date(from: "2026-09-30T00:00:01Z")!
    try expect(TeamSyncSchedule.shouldSync(now: midnight, lastSyncAt: midnight.addingTimeInterval(-30), lastActivityAt: nil, calendar: utc), "day rollover must flush without waiting for idle interval")
    let snapshot = try JSONDecoder().decode(TeamRankingSnapshot.self, from: Data(#"{"updatedAt":"2026-09-29 12:00","members":[{"id":"a","name":"A","tokens":123,"sessions":2,"online":false},{"id":"b","name":"B","tokens":99,"sessions":1,"online":true}]}"#.utf8))
    let activity = try JSONDecoder().decode(TeamActivitySnapshot.self, from: Data(#"{"members":[{"id":"a","online":true}]}"#.utf8))
    let merged = activity.applying(to: snapshot)
    try expectEqual(merged.members.map(\.tokens), [123, 99], "activity cannot change Token totals or ordering")
    try expectEqual(merged.members.map(\.online), [true, true], "partial activity must preserve unreported members")
    try expectEqual(merged.updatedAt, snapshot.updatedAt, "heartbeats cannot disguise stale accounting as fresh")
    let freshActivity = try JSONDecoder().decode(TeamActivitySnapshot.self, from: Data(#"{"members":[{"id":"a","online":true,"lastActive":"12:01","lastMessageAt":"2026-09-29T04:01:00Z"}]}"#.utf8))
    let fresh = freshActivity.applying(to: merged)
    try expectEqual(fresh.members[0].lastActive, "12:01", "presence and latest activity must update together")
    try expectEqual(fresh.members[0].lastMessageAt, "2026-09-29T04:01:00Z", "activity refresh replaces the stale finish timestamp")
    let legacy = activity.applying(to: fresh)
    try expectEqual(legacy.members[0].lastActive, "12:01", "older activity responses preserve known timing")
    try expectEqual(legacy.members[0].lastMessageAt, "2026-09-29T04:01:00Z", "missing legacy fields do not retract timing")
    let retraction = try JSONDecoder().decode(TeamActivitySnapshot.self, from: Data(#"{"members":[{"id":"a","online":false,"lastActive":"-","lastMessageAt":null}]}"#.utf8))
    let cleared = retraction.applying(to: fresh)
    try expectEqual(cleared.members[0].lastActive, "-", "new responses can explicitly retract activity display")
    try expectEqual(cleared.members[0].lastMessageAt, nil, "a new response null clears the stale finish timestamp")
    try expectEqual(cleared.members[0].online, false, "retraction also updates presence")
}

func testTeamQuotaReportUsesWeeklyPercentAndReset() throws {
    let reset = Date(timeIntervalSince1970: 2_000)
    let report = TeamQuotaReport(
        weeklyRemainingPercent: 79,
        weeklyResetsAt: reset,
        updatedAt: Date(timeIntervalSince1970: 1_000),
        source: CodexSessionQuotaCollector.source,
        limitID: CodexSessionQuotaCollector.primaryLimitID,
        planType: "pro"
    )
    try expectEqual(report.weeklyRemainingPercent, 79, "team quota should keep weekly remaining percent")
    try expectEqual(report.weeklyUsedPercent, 21, "team quota should derive weekly used percent")
    try expect(report.weeklyResetsAt != nil, "team quota should include reset time")
    try expectEqual(report.weeklyResetsAtDate, reset, "team quota should parse its reset time for client synchronization")
    try expectEqual(report.updatedAtDate, Date(timeIntervalSince1970: 1_000), "team quota should parse its update time for freshness checks")
    try expectEqual(report.source, CodexSessionQuotaCollector.source, "team quota should preserve its source for server-side echo protection")
    try expectEqual(report.limitID, CodexSessionQuotaCollector.primaryLimitID, "team quota should explicitly identify the primary Codex limit")
    try expectEqual(report.planType, "pro", "team quota should upload the official membership plan")

    let unverified = StateSnapshot(
        updatedAt: Date(timeIntervalSince1970: 1_000),
        quota: QuotaSnapshot(
            weeklyRemainingPercent: 100,
            weeklyResetsAt: reset,
            source: CodexSessionQuotaCollector.source,
            updatedAt: Date(timeIntervalSince1970: 1_000)
        )
    )
    try expectEqual(TeamQuotaReport.from(snapshot: unverified), nil, "a cached quota without an exact Codex limit id must not be uploaded")
}

func testTeamQuotaReportPreservesDualWindowsAndPrimary() throws {
    let fiveHourReset = Date(timeIntervalSince1970: 2_000)
    let weeklyReset = Date(timeIntervalSince1970: 3_000)
    let report = TeamQuotaReport(
        weeklyRemainingPercent: 47,
        weeklyResetsAt: weeklyReset,
        fiveHourRemainingPercent: 82,
        fiveHourResetsAt: fiveHourReset,
        primaryWindow: .fiveHour,
        updatedAt: Date(timeIntervalSince1970: 1_000),
        source: CodexSessionQuotaCollector.source,
        limitID: CodexSessionQuotaCollector.primaryLimitID,
        planType: "plus"
    )

    try expectEqual(report.fiveHourUsedPercent, 18, "team quota should derive 5-hour used percent")
    try expectEqual(report.weeklyUsedPercent, 53, "team quota should derive weekly used percent")
    try expectEqual(report.preferredWindow?.kind, .fiveHour, "team quota should preserve the actual primary window")
    try expectEqual(report.availableWindows.map(\.kind), [.fiveHour, .weekly], "team quota should retain both official windows")
}

func testTeamRankingURLUsesWebsiteOrigin() throws {
    let configuration = TeamSyncConfiguration(
        endpoint: URL(string: "https://meet.example.com/api/usage")!, token: "test", userID: "lu", userName: "张璐",
        team: "万合创新局", role: "Codex 使用者", codexHome: URL(fileURLWithPath: "/tmp/codex")
    )
    let service = TeamUsageSyncService(configuration: configuration)
    try expectEqual(service.websiteURL.absoluteString, "https://meet.example.com/", "website link should use the ranking origin")
    try expectEqual(service.rankingsURL().absoluteString, "https://meet.example.com/api/rankings?range=today", "menu should fetch today's ranking")
    try expectEqual(service.rankingsURL(range: "week").absoluteString, "https://meet.example.com/api/rankings?range=week", "menu should fetch this week's ranking")
    try expectEqual(service.rankingsURL(range: "month").absoluteString, "https://meet.example.com/api/rankings?range=month", "menu should fetch this month's ranking")
    try expectEqual(service.presenceURL.absoluteString, "https://meet.example.com/api/presence", "presence should use a lightweight endpoint on the ranking origin")
    let activeAt = Date(timeIntervalSince1970: 1_700_000_000)
    let taskActiveAt = activeAt.addingTimeInterval(3)
    let payload = service.makePresencePayload(lastActiveAt: activeAt, taskActiveAt: taskActiveAt, now: activeAt.addingTimeInterval(5))
    try expectEqual(payload.collector, "wanhe-codex-mac-presence", "presence payload should identify the lightweight collector")
    try expect(payload.lastActiveAt?.hasPrefix("2023-11-14T22:13:20") == true, "presence payload should contain the latest human activity timestamp")
    try expect(payload.taskActiveAt?.hasPrefix("2023-11-14T22:13:23") == true, "presence payload should contain the latest running-task activity timestamp")
    let marker = TeamUsageSyncService.presenceMarkerURL(home: URL(fileURLWithPath: "/tmp/member-home"))
    try expectEqual(marker.path, "/tmp/member-home/Library/Application Support/CodexTrafficLight/last-activity", "presence should read the monitor marker without scanning sessions")
    let taskMarker = TeamUsageSyncService.taskActivityMarkerURL(home: URL(fileURLWithPath: "/tmp/member-home"))
    try expectEqual(taskMarker.path, "/tmp/member-home/Library/Application Support/CodexTrafficLight/last-task-activity", "presence should read task activity independently from human activity")
}

func testTeamRankingDecodesLegacyTodayActivity() throws {
    let data = """
    {"updatedAt":"2026-08-21 13:50","members":[{"id":"zlu","name":"张璐","tokens":1200,"sessions":12,"streak":9,"lastActive":"13:13"}]}
    """.data(using: .utf8)!
    let ranking = try JSONDecoder().decode(TeamRankingSnapshot.self, from: data)
    try expectEqual(ranking.members.first?.tokens, 1_200, "legacy ranking should preserve today's token total")
    try expectEqual(ranking.members.first?.streak, 9, "team ranking should expose consecutive active days")
    try expectEqual(ranking.members.first?.lastActive, "13:13", "legacy ranking should expose its last update time")
    try expectEqual(ranking.members.first?.officialUsage, nil, "legacy ranking may omit official metadata")
}

func testTeamRankingDecodesRealtimePresence() throws {
    let data = """
    {"updatedAt":"2026-08-22 21:30","members":[{"id":"zlu","name":"张璐","tokens":1200,"sessions":12,"lastActive":"21:30","online":true}]}
    """.data(using: .utf8)!
    let ranking = try JSONDecoder().decode(TeamRankingSnapshot.self, from: data)
    try expectEqual(ranking.members.first?.online, true, "team ranking should expose the realtime presence flag")
}

func testTeamRankingDecodesMemberWeeklyQuota() throws {
    let data = """
    {"updatedAt":"2026-08-21 13:50","members":[{"id":"zlu","name":"张璐","tokens":1200,"sessions":12,"weeklyQuota":{"weeklyRemainingPercent":75,"weeklyUsedPercent":25,"weeklyResetsAt":"2026-08-27T03:33:23.000Z","updatedAt":"2026-08-21T08:50:31.586Z"}}]}
    """.data(using: .utf8)!
    let ranking = try JSONDecoder().decode(TeamRankingSnapshot.self, from: data)
    try expectEqual(ranking.members.first?.weeklyQuota?.weeklyRemainingPercent, 75, "team ranking should expose each member's weekly remaining percent")
    try expectEqual(ranking.members.first?.weeklyQuota?.weeklyResetsAt, "2026-08-27T03:33:23.000Z", "team ranking should expose each member's weekly reset time")
    try expectEqual(ranking.weeklyQuota(for: "ZLU")?.weeklyRemainingPercent, 75, "status bars should resolve the shared member quota case-insensitively")
    try expectEqual(ranking.weeklyQuota(for: "missing"), nil, "unknown members should not inherit another person's quota")
}

func testTeamRankingDecodesFiveHourQuota() throws {
    let data = """
    {"updatedAt":"2026-08-26 13:50","members":[{"id":"zhanghaiqiang","name":"张海强","tokens":1200,"sessions":12,"weeklyQuota":{"fiveHourRemainingPercent":82,"fiveHourUsedPercent":18,"fiveHourResetsAt":"2026-08-26T08:33:23.000Z","primaryWindow":"five_hour","updatedAt":"2026-08-26T03:50:31.586Z","planType":"plus"}}]}
    """.data(using: .utf8)!
    let ranking = try JSONDecoder().decode(TeamRankingSnapshot.self, from: data)
    let quota = ranking.quota(for: "ZHANGHAIQIANG")

    try expectEqual(quota?.fiveHourRemainingPercent, 82, "team ranking should expose a member's 5-hour remaining percent")
    try expectEqual(quota?.weeklyRemainingPercent, nil, "5-hour-only ranking data must not invent a weekly value")
    try expectEqual(quota?.preferredWindow?.kind, .fiveHour, "status bars should display the actual 5-hour primary window")
}

func testTeamRankingDistinguishesJoinedMemberFromInvitePlaceholder() throws {
    let data = """
    {"updatedAt":"2026-08-21 18:30","members":[
      {"id":"qiubo","name":"仇博","tokens":0,"sessions":0,"joined":true,"tokenSource":"collector","devices":[{"id":"device-1","name":"MacBook Pro"}]},
      {"id":"yangang","name":"杨昂","tokens":0,"sessions":0,"joined":false,"tokenSource":"collector","devices":[],"officialUsage":null,"weeklyQuota":null}
    ]}
    """.data(using: .utf8)!
    let ranking = try JSONDecoder().decode(TeamRankingSnapshot.self, from: data)
    try expectEqual(ranking.members[0].hasEverJoined, true, "a registered device means the member has joined even before first usage")
    try expectEqual(ranking.members[1].hasEverJoined, false, "an invite placeholder without device or usage has not joined")
    let sorted = ranking.members.sorted {
        if $0.hasEverJoined != $1.hasEverJoined { return $0.hasEverJoined }
        if $0.tokens != $1.tokens { return $0.tokens > $1.tokens }
        return $0.sessions > $1.sessions
    }
    try expectEqual(sorted.map(\.id), ["qiubo", "yangang"], "joined members should rank ahead of invite placeholders even with zero tokens")
}

func testStatusBarHighlightsMatchWebsitePriorityAndWorkday() throws {
    let todayJSON = """
    {"updatedAt":"2026-09-15","members":[
      {"id":"a","name":"A","tokens":100,"sessions":10,"joined":true},
      {"id":"b","name":"B","tokens":90,"sessions":9,"joined":true},
      {"id":"c","name":"C","tokens":80,"sessions":8,"joined":true},
      {"id":"d","name":"D","tokens":70,"sessions":20,"joined":true},
      {"id":"e","name":"E","tokens":60,"sessions":7,"joined":true,"dayGrindDay":"2026-09-15","dayGrindTime":"05:30"},
      {"id":"f","name":"F","tokens":50,"sessions":6,"joined":true,"dayGrindDay":"2026-09-15","dayGrindTime":"06:30","nightGrindDay":"2026-09-14","nightGrindTime":"04:00"},
      {"id":"g","name":"G","tokens":40,"sessions":5,"joined":true,"nightGrindDay":"2026-09-14","nightGrindTime":"03:00","streak":9,"weeklyQuota":{"weeklyRemainingPercent":30,"primaryWindow":"weekly","updatedAt":"2026-09-15"}},
      {"id":"h","name":"H","tokens":30,"sessions":4,"joined":true,"weeklyQuota":{"weeklyRemainingPercent":80,"primaryWindow":"weekly","updatedAt":"2026-09-15"}},
      {"id":"i","name":"I","tokens":20,"sessions":3,"joined":true,"streak":12},
      {"id":"placeholder","name":"未加入","tokens":1000,"sessions":100,"joined":false}
    ]}
    """
    let weekJSON = """
    {"updatedAt":"2026-09-15","members":[{"id":"a","name":"A","tokens":1000,"sessions":0},{"id":"b","name":"B","tokens":2000,"sessions":0},{"id":"c","name":"C","tokens":900,"sessions":0},{"id":"d","name":"D","tokens":800,"sessions":0},{"id":"e","name":"E","tokens":700,"sessions":0},{"id":"f","name":"F","tokens":600,"sessions":0},{"id":"g","name":"G","tokens":500,"sessions":0},{"id":"h","name":"H","tokens":400,"sessions":0},{"id":"i","name":"I","tokens":300,"sessions":0}]}
    """
    let monthJSON = """
    {"updatedAt":"2026-09-15","members":[{"id":"a","name":"A","tokens":1000,"sessions":0},{"id":"b","name":"B","tokens":900,"sessions":0},{"id":"c","name":"C","tokens":3000,"sessions":0},{"id":"d","name":"D","tokens":800,"sessions":0},{"id":"e","name":"E","tokens":700,"sessions":0},{"id":"f","name":"F","tokens":600,"sessions":0},{"id":"g","name":"G","tokens":500,"sessions":0},{"id":"h","name":"H","tokens":400,"sessions":0},{"id":"i","name":"I","tokens":300,"sessions":0}]}
    """
    let decoder = JSONDecoder()
    let today = try decoder.decode(TeamRankingSnapshot.self, from: Data(todayJSON.utf8))
    let week = try decoder.decode(TeamRankingSnapshot.self, from: Data(weekJSON.utf8))
    let month = try decoder.decode(TeamRankingSnapshot.self, from: Data(monthJSON.utf8))
    let labels = MemberHighlights.calculate(today: today, week: week, month: month, workday: "2026-09-15").mapValues(\.label)
    try expectEqual(labels, ["a":"今日领跑", "b":"本周领跑", "c":"本月领跑", "d":"对话最多", "e":"起得最早", "f":"收工最晚", "h":"余额最足", "i":"连搓多天"], "status bar should use the same website winner order and labels")
    try expectEqual(today.members[4].dayGrindDay, "2026-09-15", "ranking should decode the current workday used by website tags")
    try expectEqual(today.members[5].nightGrindDay, "2026-09-14", "ranking should decode the settled previous workday used by website tags")
    let iso = ISO8601DateFormatter()
    try expectEqual(MemberHighlights.workday(at: iso.date(from: "2026-09-14T21:00:00Z")!), "2026-09-14", "workday should not settle before 05:01 China time")
    try expectEqual(MemberHighlights.workday(at: iso.date(from: "2026-09-14T21:01:00Z")!), "2026-09-15", "workday should settle at 05:01 China time")
}

func testAvatarDiskCachePersistsByRemoteURL() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let cache = AvatarDiskCache(directoryURL: root.appendingPathComponent("avatars"))
    defer { try? FileManager.default.removeItem(at: root) }

    let firstURL = URL(string: "https://c.wanhe.cn/avatars/58.png")!
    let secondURL = URL(string: "https://c.wanhe.cn/avatars/193.png")!
    let imageData = Data([0x89, 0x50, 0x4E, 0x47])
    try cache.store(imageData, for: firstURL)

    try expectEqual(cache.data(for: firstURL), imageData, "avatar cache should return persisted data without a network request")
    try expect(cache.fileURL(for: firstURL) != cache.fileURL(for: secondURL), "different avatar URLs should use different cache files")
    try expectEqual(cache.fileURL(for: firstURL).pathExtension, "png", "avatar cache should preserve a safe image extension")
}

func testOfficialCodexUsageParsesDailyBuckets() throws {
    let data = """
    {"summary":{"lifetimeTokens":1200,"peakDailyTokens":700},"dailyUsageBuckets":[{"startDate":"2026-08-20","tokens":500},{"startDate":"2026-08-21","tokens":700}],"threadUsage":null}
    """.data(using: .utf8)!
    let report = try OfficialCodexUsageCollector.parse(data, now: Date(timeIntervalSince1970: 1_000))
    try expectEqual(report.lifetimeTokens, 1_200, "official usage should read lifetime tokens")
    try expectEqual(report.dailyUsageBuckets.last?.tokens, 700, "official usage should read daily token buckets")
    try expectEqual(report.dataThrough, "2026-08-21", "official usage should expose its latest settled day")
}

func testOfficialUsageRejectsProtocolErrorsWithoutWaitingForTimeout() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fake = root.appendingPathComponent("codex-fixture")
    let script = """
    #!/bin/sh
    read -r request
    echo '{"id":1,"result":{}}'
    read -r request
    read -r request
    echo '{"id":2,"error":{"code":-32601,"message":"private-fixture-value"}}'
    read -r request
    """
    try script.write(to: fake, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    let started = Date()
    do {
        _ = try OfficialCodexUsageCollector(codexBinary: fake.path, initializeTimeout: 4, usageTimeout: 4).fetch()
        throw TestFailure(description: "expected protocol rejection")
    } catch OfficialCodexUsageError.requestRejected {
        try expect(Date().timeIntervalSince(started) < 3, "an explicit RPC error must not wait for the usage timeout")
    }
}

func testOfficialCodexUsageAcceptsNullableSummary() throws {
    let data = #"{"summary":{"lifetimeTokens":null,"peakDailyTokens":null},"dailyUsageBuckets":[{"startDate":"2026-09-04","tokens":700}]}"#.data(using: .utf8)!
    let report = try OfficialCodexUsageCollector.parse(data)
    try expect(report.lifetimeTokens == nil && report.peakDailyTokens == nil, "unavailable summaries must remain unknown")
    try expectEqual(report.dailyUsageBuckets.first?.tokens, 700, "valid buckets must survive unavailable summary values")
    let empty = try OfficialCodexUsageCollector.parse(#"{"summary":{},"dailyUsageBuckets":null}"#.data(using: .utf8)!)
    try expect(empty.dataThrough == nil, "unavailable daily buckets must not invent a settled day")
    let roundTrip = try JSONDecoder().decode(OfficialCodexUsageReport.self, from: JSONEncoder().encode(report))
    try expectEqual(roundTrip, report, "nullable report must survive the disk cache")
}

func testOfficialUsageFallsBackWithoutLeakingErrors() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func fixture(_ name: String, response: String, initialize: Bool = true) throws -> String {
        let file = root.appendingPathComponent(name)
        let script = initialize ? """
        #!/bin/sh
        read -r request
        echo '{"id":1,"result":{}}'
        read -r request
        read -r request
        echo '\(response)'
        read -r request
        """ : "#!/bin/sh\nexit 1\n"
        try script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file.path
    }
    let rejected = try fixture("unsupported", response: #"{"id":2,"error":{"code":-32601,"message":"private-error"}}"#)
    let invalid = try fixture("invalid", response: #"{"id":2,"result":{"private":"value"}}"#)
    let exited = try fixture("exited", response: "", initialize: false)
    let working = try fixture("working", response: #"{"id":2,"result":{"summary":{"lifetimeTokens":700},"dailyUsageBuckets":[{"startDate":"2026-09-30","tokens":700}]}}"#)
    for failure in [root.appendingPathComponent("missing").path, rejected, invalid, exited] {
        let report = try OfficialCodexUsageCollector(codexBinaries: [failure, working], initializeTimeout: 2, usageTimeout: 2).fetch()
        try expectEqual(report.lifetimeTokens, 700, "another official binary should recover a failed reader")
    }
    let hanging = root.appendingPathComponent("hanging")
    try "#!/bin/sh\nread -r request\nread -r request\n".write(to: hanging, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hanging.path)
    let started = Date()
    let recovered = try OfficialCodexUsageCollector(codexBinaries: [hanging.path, working], initializeTimeout: 2, usageTimeout: 2).fetch()
    try expectEqual(recovered.lifetimeTokens, 700, "a hanging reader must leave time for fallback")
    try expect(Date().timeIntervalSince(started) < 4.5, "all attempts must share one bounded timeout")
    do {
        _ = try OfficialCodexUsageCollector(codexBinary: rejected, initializeTimeout: 2, usageTimeout: 2).fetch()
        throw TestFailure(description: "explicit override must not silently choose another reader")
    } catch OfficialCodexUsageError.requestRejected {
        try expect(!String(describing: OfficialCodexUsageError.requestRejected).contains("private-error"), "errors must not expose remote private text")
    }
}

func testOfficialUsageDerivesStableAccountFingerprint() throws {
    let nested = #"{"account":{"email":"  Team@Example.com "},"planType":"team"}"#.data(using: .utf8)!
    let fingerprint = OfficialCodexUsageCollector.accountFingerprint(fromAccountRead: nested)
    try expectEqual(fingerprint?.count, 16, "fingerprint should be a truncated salted hash")
    let flat = OfficialCodexUsageCollector.accountFingerprint(fromAccountRead: #"{"email":"team@example.com"}"#.data(using: .utf8)!)
    try expectEqual(flat, fingerprint, "normalization must keep one account on one fingerprint")
    let other = OfficialCodexUsageCollector.accountFingerprint(fromAccountRead: #"{"email":"other@example.com"}"#.data(using: .utf8)!)
    try expect(other != fingerprint && other != nil, "different accounts must produce different fingerprints")
    try expect(OfficialCodexUsageCollector.accountFingerprint(fromAccountRead: Data("not json".utf8)) == nil, "invalid payloads must not fail usage sync")
    try expect(OfficialCodexUsageCollector.accountFingerprint(fromAccountRead: #"{"planType":"team"}"#.data(using: .utf8)!) == nil, "missing identifiers must stay unknown")
    let raw = String(data: try JSONEncoder().encode(OfficialCodexUsageReport(
        lifetimeTokens: 1, peakDailyTokens: 1, dailyUsageBuckets: [], updatedAt: "2026-09-05T00:00:00Z", accountFingerprint: fingerprint
    )), encoding: .utf8)!
    try expect(raw.contains("accountFingerprint"), "the fingerprint must ride along to the server")
    try expect(!raw.contains("team@example.com"), "the raw account identifier must never leave the device")
}

func testTeamPayloadPreservesLocalDataWithoutOfficialUsage() throws {
    let fixture = #"{"collector":"wanhe-codex-mac-menu","collectedAt":"2026-09-05T04:00:00Z","profile":{"userId":"fixture","userName":"Fixture","team":"Test","role":"Test","avatar":"T"},"device":{"id":"fixture","kind":"mac","name":"Fixture","modelIdentifier":"Test","legacyIds":[]},"todayLiveUsage":{"day":"2026-09-05","tokens":123,"updatedAt":"2026-09-05T04:00:00Z","source":"local_live_increment"},"sessionActivity":[{"sessionId":"fixture-session","day":"2026-09-05"}],"interactionSummary":[],"grindHistory":[{"grindDay":"2026-09-05","dayGrindTime":"12:00"}],"grindHistoryMode":"interaction_v7","projects":[],"inputEvents":[],"sessions":[]}"#.data(using: .utf8)!
    var payload = try JSONDecoder().decode(TeamUsagePayload.self, from: fixture)
    try expect(payload.officialUsage == nil, "a new install may have no official cache")
    let data = try JSONEncoder().encode(payload)
    let encoded = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    try expect(encoded["officialUsage"] == nil, "missing official usage must be omitted rather than sent as zero")
    try expect((encoded["usageOnly"] as? Bool) == true, "upload must declare usage-only mode")
    let live = encoded["todayLiveUsage"] as? [String: Any]
    try expectEqual(live?["tokens"] as? Int, 123, "local tokens must survive")
    for key in ["sessionActivity", "interactionSummary", "grindHistory", "projects", "inputEvents", "sessions", "quotaDiagnostic"] {
        try expect(encoded[key] == nil, "\(key) must be omitted from upload")
    }
    try expectEqual((encoded["profile"] as? [String: Any])?.count, 1, "profile must contain only the user ID")
    try expectEqual((encoded["device"] as? [String: Any])?.count, 1, "device must contain only the device ID")
    payload.client = .current
    payload.updaterHealth = try JSONDecoder().decode(TeamUpdaterHealth.self, from: Data(#"{"status":"healthy","checkedAt":"2026-09-05T04:00:00Z","path":"private-home","token":"private-token"}"#.utf8))
    let diagnosticsData = try JSONEncoder().encode(payload)
    let diagnostics = try JSONSerialization.jsonObject(with: diagnosticsData) as! [String: Any]
    let client = diagnostics["client"] as! [String: Any]
    try expectEqual(client["version"] as? String, ClientVersion.current, "normal usage reports the running app build")
    try expectEqual(client["platform"] as? String, "mac", "platform is explicit")
    try expectEqual(Set(client.keys), Set(["version", "platform", "capabilities"]), "client metadata stays bounded")
    try expectEqual(Set((diagnostics["updaterHealth"] as! [String: Any]).keys), Set(["status", "checkedAt"]), "updater diagnostics never include paths or secrets")
    try expect(!String(decoding: diagnosticsData, as: UTF8.self).contains("private-"), "usage-only diagnostic projection discards private source fields")
    for key in ["sessions", "projects", "inputEvents", "quotaDiagnostic"] {
        try expect(diagnostics[key] == nil, "client metadata must not expand private usage-only payload")
    }
    payload.chatUsage = try JSONDecoder().decode(ChatUsageReport.self, from: JSONSerialization.data(withJSONObject: ["collectedAt": "2026-09-05T04:00:00Z", "rows": [["id": String(repeating: "a", count: 64), "title": "真实聊天标题", "weeklyPercent": 120.5, "subagents": 2]]]))
    let chatEncoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as! [String: Any]
    let chatReport = chatEncoded["chatUsage"] as! [String: Any]
    let chatRow = (chatReport["rows"] as! [[String: Any]])[0]
    try expectEqual(chatRow["weeklyPercent"] as? Double, 120.5, "official lifetime percentages are not clamped to 100")
    try expect(chatRow["credits"] == nil, "unknown credits must never become zero")
    try expectEqual(Set(chatRow.keys), Set(["id", "title", "weeklyPercent", "subagents"]), "chat upload must contain no raw IDs, prompts, credentials or paths")
    payload.interactionSummary = [
        TeamSessionInteractionSummary(sessionId: "private-session-a", day: "2026-09-05", firstDayUserAt: "2026-09-05T01:00:00.000Z", lastDayUserAt: "2026-09-05T14:00:00.000Z", dayTurnCount: 17),
        TeamSessionInteractionSummary(sessionId: "private-session-b", day: "2026-09-05", firstDayUserAt: "2026-09-05T02:00:00.000Z", lastDayUserAt: "2026-09-05T15:00:00.000Z", lastNightUserAt: "2026-09-05T18:30:00.000Z", nightTurnCount: 9),
        TeamSessionInteractionSummary(sessionId: "private-session-c", day: "2026-09-06", lastNightUserAt: "2026-09-06T18:00:00.000Z"),
    ]
    let timedData = try JSONEncoder().encode(payload)
    let timed = try JSONSerialization.jsonObject(with: timedData) as! [String: Any]
    let timestamps = timed["interactionSummary"] as! [[String: String]]
    try expectEqual(timestamps.count, 2, "upload aggregates conversations into dates")
    try expectEqual(timestamps[0], ["sessionId": "workday", "day": "2026-09-05", "firstDayUserAt": "2026-09-05T01:00:00.000Z", "lastDayUserAt": "2026-09-05T15:00:00.000Z", "lastNightUserAt": "2026-09-05T18:30:00.000Z"], "retain only daily timestamp bounds and a constant protocol key")
    try expectEqual(timestamps[1], ["sessionId": "workday", "day": "2026-09-06", "lastNightUserAt": "2026-09-06T18:00:00.000Z"], "a late-night-only date must not invent a start")
    try expectEqual(timed["grindHistoryMode"] as? String, "interaction_v7", "server must recognize timestamp updates")
    try expect(!String(decoding: timedData, as: UTF8.self).contains("private-session"), "real conversation IDs must stay local")
    for key in ["projects", "inputEvents", "sessionActivity", "sessions", "grindHistory", "quotaDiagnostic"] {
        try expect(timed[key] == nil, "restoring timestamps must not restore \(key)")
    }
    let presenceFixture = #"{"collector":"test","collectedAt":"2026-09-05T04:00:00Z","device":{"id":"fixture","kind":"mac","name":"Private","modelIdentifier":"Test","legacyIds":[]},"lastActiveAt":"2026-09-05T03:59:00Z","taskActiveAt":"2026-09-05T03:59:00Z","todayLiveUsage":{"day":"2026-09-05","tokens":123,"updatedAt":"2026-09-05T04:00:00Z","source":"local_live_increment"}}"#.data(using: .utf8)!
    let presence = try JSONDecoder().decode(TeamPresencePayload.self, from: presenceFixture)
    let presenceJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(presence)) as! [String: Any]
    try expectEqual(Set(presenceJSON.keys), Set(["collector", "collectedAt", "lastActiveAt", "taskActiveAt"]), "presence must contain only activity times and protocol metadata")
}

func testSessionCounterUsesLocalFilenameAndMetadataWithoutReadingContents() throws {
    let counter = CodexSessionFileCounter()
    let date = counter.timestampFromFilename("rollout-2026-08-20T15-20-05-01a01e0a-969e-7b82-82e3-cb289445d9be.jsonl")
    try expect(date != nil, "session counter should read the timestamp encoded in a filename")
    try expectEqual(Int(date!.timeIntervalSince1970), 1_787_210_405, "session counter should treat the filename timestamp as Shanghai local time")

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = root.appendingPathComponent("sessions/2026/08/20")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-08-20T15-20-05-01a01e0a-969e-7b82-82e3-cb289445d9be.jsonl")
    try "private conversation text that must not be inspected".write(to: file, atomically: true, encoding: .utf8)
    let modifiedAt = ISO8601DateFormatter().date(from: "2026-08-21T14:28:00Z")!
    try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: file.path)

    let activity = counter.collect(codexHome: root, days: 7, now: modifiedAt).first
    try expectEqual(activity?.day, "2026-08-20", "session day should continue to come from the filename")
    let activityFormatter = ISO8601DateFormatter()
    activityFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let activityDate = activity?.updatedAt.flatMap { activityFormatter.date(from: $0) }
    try expectEqual(Int(activityDate?.timeIntervalSince1970 ?? 0), Int(modifiedAt.timeIntervalSince1970), "recent activity should come from file metadata")
    let startedDate = activity?.startedAt.flatMap { activityFormatter.date(from: $0) }
    try expectEqual(Int(startedDate?.timeIntervalSince1970 ?? 0), Int(date!.timeIntervalSince1970), "session start should come from filename metadata")
}

func testGrindHistoryCollectorReadsOnlyEventTimestamps() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = root.appendingPathComponent("sessions/2026/08/22")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-08-22T00-55-00-01a01e0a-969e-7b82-82e3-cb289445d9be.jsonl")
    let contents = [
        #"{"timestamp":"2026-08-20T22:25:00.000Z","type":"session_meta","payload":{"private":"do not inspect"}}"#,
        #"{"timestamp":"2026-08-21T15:15:00.000Z","type":"event_msg","payload":{"type":"agent_message","private":"do not inspect"}}"#,
        #"{"timestamp":"2026-08-21T17:56:28.000Z","type":"event_msg","payload":{"type":"user_message","private":"do not inspect"}}"#,
        #"{"timestamp":"2026-08-21T18:04:52.000Z","type":"response_item","payload":{"type":"message","role":"user","private":"do not inspect"}}"#,
        #"{"timestamp":"2026-08-21T19:06:08.000Z","type":"event_msg","payload":{"type":"agent_message","private":"do not inspect"}}"#,
        #"{"timestamp":"2026-08-21T22:14:00.000Z","type":"event_msg","payload":{"type":"agent_message","private":"do not inspect"}}"#,
    ].joined(separator: "\n").appending("\n")
    try contents.write(to: file, atomically: true, encoding: .utf8)
    let morningFile = sessions.appendingPathComponent("rollout-2026-08-22T09-42-45-01a02722-77db-79d0-af46-8e9267c19584.jsonl")
    try [
        #"{"timestamp":"2026-08-22T01:42:47.000Z","type":"session_meta","payload":{"private":"do not inspect"}}"#,
        #"{"timestamp":"2026-08-22T02:30:00.000Z","type":"response_item","payload":{"type":"message","role":"user","private":"do not inspect"}}"#,
    ].joined(separator: "\n").appending("\n")
        .write(to: morningFile, atomically: true, encoding: .utf8)
    let continuedConversation = sessions.appendingPathComponent("rollout-2026-08-21T19-30-00-01a025a7-5636-7730-a6f7-b0c98fae3d95.jsonl")
    try [
        #"{"timestamp":"2026-08-21T11:30:00.000Z","type":"session_meta","payload":{}}"#,
        #"{"timestamp":"2026-08-22T02:03:00.000Z","type":"event_msg","payload":{"type":"user_message","message":"first authored turn"}}"#,
        #"{"timestamp":"2026-08-22T02:03:00.500Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"first authored turn"}]}}"#,
        #"{"timestamp":"2026-08-22T02:08:12.000Z","type":"event_msg","payload":{"type":"user_message"}}"#,
        #"{"timestamp":"2026-08-22T02:08:12.400Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"second authored turn"}]}}"#,
    ].joined(separator: "\n").appending("\n")
        .write(to: continuedConversation, atomically: true, encoding: .utf8)
    let environmentOnlyConversation = sessions.appendingPathComponent("rollout-2026-08-22T07-31-00-01a02710-a3b7-7a12-8f5e-1de50869504a.jsonl")
    try #"{"timestamp":"2026-08-21T23:31:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Continue where you left off. The previous model attempt failed or timed out."},{"type":"input_text","text":"自动重放的原始任务内容不应计为真人开工"},{"type":"input_image","image_url":"hidden"}]}}"#
        .write(to: environmentOnlyConversation, atomically: true, encoding: .utf8)
    let laterNewConversation = sessions.appendingPathComponent("rollout-2026-08-22T10-57-13-01a02766-a3b7-7a12-8f5e-1de50869504a.jsonl")
    try [
        #"{"timestamp":"2026-08-22T02:57:13.000Z","type":"session_meta","payload":{}}"#,
        #"{"timestamp":"2026-08-22T02:57:20.000Z","type":"response_item","payload":{"type":"message","role":"user"}}"#,
    ].joined(separator: "\n").appending("\n")
        .write(to: laterNewConversation, atomically: true, encoding: .utf8)
    let afternoonOnly = sessions.appendingPathComponent("rollout-2026-08-23T14-15-00-01a027ce-7a41-75a3-9277-aaf9945bc022.jsonl")
    try #"{"timestamp":"2026-08-23T06:15:09.000Z","type":"response_item","payload":{"type":"message","role":"user"}}"#
        .write(to: afternoonOnly, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-08-23T08:00:00Z")!
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: morningFile.path)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: continuedConversation.path)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: environmentOnlyConversation.path)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: laterNewConversation.path)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: afternoonOnly.path)

    let report = CodexGrindHistoryCollector().collectDetailed(codexHome: root, days: 30, now: now)
    try expectEqual(report.legacyUnknownHistory, [
        TeamGrindHistoryDay(grindDay: "2026-08-22", dayGrindTime: "10:03", nightGrindTime: nil, inputProvenance: "legacy_unknown"),
    ], "grind history should require authored text and ignore attachment-only or environment-only setup")
    try expect(report.sessions.isEmpty, "missing protocol attribution must remain separate from confirmed human statistics")
    let continued = report.legacyUnknownSessions.first { $0.sessionId == "01a025a7-5636-7730-a6f7-b0c98fae3d95" && $0.day == "2026-08-22" }
    try expectEqual(continued?.dayTurnCount, 2, "interaction summary should deduplicate duplicate encodings of one user turn")
    try expectEqual(continued?.firstDayUserAt, "2026-08-22T02:03:00.500Z", "interaction summary should retain the first authored turn in an old conversation")
    try expectEqual(continued?.lastDayUserAt, "2026-08-22T02:08:12.400Z", "interaction summary should retain the last authored turn in an old conversation")
}

func testTodayLiveCollectorStartsAtEOFAndCountsOnlyAppendedUsage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = root.appendingPathComponent("codex/sessions/2026/08/21")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let file = sessions.appendingPathComponent("rollout-2026-08-21T01-00-00-11111111-1111-1111-1111-111111111111.jsonl")
    try "{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"private text\"}}\n".write(to: file, atomically: true, encoding: .utf8)
    let formatter = ISO8601DateFormatter()
    let now = formatter.date(from: "2026-08-21T03:00:00Z")!
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    let collector = TodayCodexUsageCollector(stateURL: stateURL)

    let baseline = collector.collect(codexHome: root.appendingPathComponent("codex"), now: now)
    try expectEqual(baseline.tokens, 0, "collector should baseline existing files at EOF")

    let appended = "{\"type\":\"event_msg\",\"timestamp\":\"2026-08-21T03:01:00.000Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"total_tokens\":50},\"total_token_usage\":{\"total_tokens\":150}}}}\n"
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(appended.utf8))
    try handle.close()
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: file.path)

    let updated = collector.collect(codexHome: root.appendingPathComponent("codex"), now: now.addingTimeInterval(60))
    try expectEqual(updated.tokens, 50, "collector should count the newly appended turn only")
    try expectEqual(updated.utcDay, nil, "a mid-day baseline must not pretend it observed the whole settlement day")
    try expectEqual(updated.utcTokens, nil, "UTC continuation stays unavailable until the first observed rollover")
    let unchanged = collector.collect(codexHome: root.appendingPathComponent("codex"), now: now.addingTimeInterval(120))
    try expectEqual(unchanged.tokens, 50, "collector should not count an appended event twice")
    try expectEqual(collector.cachedReport(now: now.addingTimeInterval(120))?.updatedAt, unchanged.updatedAt, "quiet scans persist their coverage checkpoint without changing the counter")
    let persisted = try String(contentsOf: stateURL, encoding: .utf8)
    try expect(!persisted.contains("private text"), "collector state must never persist conversation text")
    try expect(persisted.contains("11111111-1111-1111-1111-111111111111"), "active cumulative session state must survive pruning")
    let batch = try TokenCollectionAudit(root: stateURL.deletingLastPathComponent().appendingPathComponent("token-audit")).nextBatch()!
    try expect(batch.events.contains { $0.kind == "increment" && $0.values["counted"] == 50 && $0.values["cumulative"] == 150 }, "source event and the actual decision are journaled")
    try expect(!String(data: try JSONEncoder().encode(batch), encoding: .utf8)!.contains("private text"), "audit contains no conversation text")

}

func testTodayLiveCollectorRejectsSplitInheritedSpikeInNewShortSession() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = root.appendingPathComponent("codex/archived_sessions")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let formatter = ISO8601DateFormatter()
    let baselineTime = formatter.date(from: "2026-08-26T03:40:00Z")!
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    _ = collector.collect(codexHome: root.appendingPathComponent("codex"), now: baselineTime)

    let goodFile = sessions.appendingPathComponent("rollout-2026-08-26T03-46-00-44444444-4444-4444-4444-444444444444.jsonl")
    let goodLines = [
        #"{"type":"event_msg","timestamp":"2026-08-26T03:47:49.000Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":100},"total_token_usage":{"total_tokens":100}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T03:47:51.000Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":50},"total_token_usage":{"total_tokens":150}}}}"#,
    ].joined(separator: "\n") + "\n"
    try goodLines.write(to: goodFile, atomically: true, encoding: .utf8)

    let badFile = sessions.appendingPathComponent("rollout-2026-08-26T03-47-48-33333333-3333-3333-3333-333333333333.jsonl")
    let badLines = (0..<80).map { index in
        let second = 49 + (index % 5)
        let cumulative = (index + 1) * 1_500_000_000
        return #"{"type":"event_msg","timestamp":"2026-08-26T03:47:\#(String(format: "%02d", second)).000Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":1500000000},"total_token_usage":{"total_tokens":\#(cumulative)}}}}"#
    }.joined(separator: "\n") + "\n"
    try badLines.write(to: badFile, atomically: true, encoding: .utf8)

    let now = formatter.date(from: "2026-08-26T03:48:00Z")!
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: goodFile.path)
    try FileManager.default.setAttributes([.modificationDate: formatter.date(from: "2026-08-26T03:47:53Z")!], ofItemAtPath: badFile.path)

    let report = collector.collect(
        codexHome: root.appendingPathComponent("codex"),
        now: now
    )
    try expectEqual(report.tokens, 150, "a normal new session should survive while overflow spikes are discarded")
    try expectEqual(report.pendingTokens, 80 * 1_500_000_000, "every overflow turn should remain available for audit")
    try expectEqual(report.anomalyCount, 80, "split inherited turns should be counted without entering confirmed usage")
    try expectEqual(report.recent30MinuteTokens, 150, "the recent window must include confirmed usage only")
    try expectEqual(report.utcTokens, nil, "a mid-day baseline still must not claim a complete UTC continuation")
    try expectEqual(report.counterVersion, 4, "validated reports retain the audited counter protocol")
    let persisted = try String(contentsOf: stateURL, encoding: .utf8)
    try expect(persisted.contains(#""eventValidationVersion":6"#), "the lightweight validation migration must not rescan again")
}

func testTodayLiveCollectorQuarantinesKnownTailAndKeepsLaterWorkMoving() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("known-token-tail-\(UUID().uuidString)")
    let sessions = root.appendingPathComponent("codex/sessions")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let file = sessions.appendingPathComponent("rollout-2026-08-26T04-00-00-55555555-5555-5555-5555-555555555555.jsonl")
    try "{\"type\":\"session_meta\",\"payload\":{}}\n".write(to: file, atomically: true, encoding: .utf8)
    let formatter = ISO8601DateFormatter()
    let baseline = formatter.date(from: "2026-08-26T04:00:00Z")!
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    _ = collector.collect(codexHome: root.appendingPathComponent("codex"), now: baseline)

    let rows = [
        #"{"type":"event_msg","timestamp":"2026-08-26T04:01:00.000Z","payload":{"type":"token_count","info":{"model_context_window":258400,"last_token_usage":{"total_tokens":1500000000},"total_token_usage":{"total_tokens":1500000000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T04:01:30.000Z","payload":{"type":"token_count","info":{"model_context_window":100000000,"last_token_usage":{"total_tokens":60000000},"total_token_usage":{"total_tokens":1560000000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T04:02:00.000Z","payload":{"type":"token_count","info":{"model_context_window":10000000,"last_token_usage":{"input_tokens":4000000,"cached_input_tokens":3500000,"cache_write_input_tokens":0,"output_tokens":1000000,"reasoning_output_tokens":500000,"total_tokens":5000000},"total_token_usage":{"input_tokens":1564000000,"cached_input_tokens":3500000,"cache_write_input_tokens":0,"output_tokens":1000000,"reasoning_output_tokens":500000,"total_tokens":1565000000}}}}"#,
    ].joined(separator: "\n") + "\n"
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(rows.utf8))
    try handle.close()

    let report = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T04:03:00Z")!)
    try expectEqual(report.tokens, 65_000_000, "valid high-volume usage must count while the overflow tail stays isolated")
    try expectEqual(report.pendingTokens, 1_500_000_000, "only the overflow event should be quarantined")
    try expectEqual(report.anomalyCount, 1, "only the overflow tail remains anomalous")
    try expectEqual(report.recent30MinuteTokens, 65_000_000, "the recent window reports valid volume without a hard ceiling")

    let cached = collector.cachedReport(now: formatter.date(from: "2026-08-26T04:04:00Z")!)
    try expectEqual(cached?.pendingTokens, 1_500_000_000, "presence heartbeats must preserve pending usage")
    try expectEqual(cached?.anomalyCount, 1, "presence heartbeats must preserve the anomaly count")
    try expectEqual(cached?.recent30MinuteTokens, 65_000_000, "presence heartbeats must preserve confirmed recent usage")
    let persisted = try String(contentsOf: stateURL, encoding: .utf8)
    try expect(!persisted.contains("private conversation"), "token anomaly state must never persist conversation text")
}

func testTodayLiveCollectorKeepsNormalDeltasAndDoesNotDoubleCountCachedInput() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("normal-token-tail-\(UUID().uuidString)")
    let sessions = root.appendingPathComponent("codex/sessions")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-08-26T05-00-00-66666666-6666-6666-6666-666666666666.jsonl")
    try "{\"type\":\"session_meta\",\"payload\":{}}\n".write(to: file, atomically: true, encoding: .utf8)
    let formatter = ISO8601DateFormatter()
    let baseline = formatter.date(from: "2026-08-26T05:00:00Z")!
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    _ = collector.collect(codexHome: root.appendingPathComponent("codex"), now: baseline)
    let rows = [
        #"{"type":"event_msg","timestamp":"2026-08-26T05:01:00.000Z","payload":{"type":"token_count","info":{"model_context_window":300000,"last_token_usage":{"input_tokens":100000,"cached_input_tokens":80000,"cache_write_input_tokens":0,"output_tokens":20000,"reasoning_output_tokens":10000,"total_tokens":120000},"total_token_usage":{"input_tokens":100000,"cached_input_tokens":80000,"cache_write_input_tokens":0,"output_tokens":20000,"reasoning_output_tokens":10000,"total_tokens":120000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T05:02:00.000Z","payload":{"type":"token_count","info":{"model_context_window":300000,"last_token_usage":{"input_tokens":120000,"cached_input_tokens":90000,"cache_write_input_tokens":0,"output_tokens":30000,"reasoning_output_tokens":15000,"total_tokens":150000},"total_token_usage":{"input_tokens":220000,"cached_input_tokens":170000,"cache_write_input_tokens":0,"output_tokens":50000,"reasoning_output_tokens":25000,"total_tokens":270000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T05:02:30.000Z","payload":{"type":"token_count","info":{"model_context_window":300000,"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"cache_write_input_tokens":0,"output_tokens":0,"reasoning_output_tokens":0,"total_tokens":22725},"total_token_usage":{"input_tokens":242725,"cached_input_tokens":170000,"cache_write_input_tokens":0,"output_tokens":50000,"reasoning_output_tokens":25000,"total_tokens":292725}}}}"#,
    ].joined(separator: "\n") + "\n"
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(rows.utf8))
    try handle.close()
    let report = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T05:03:00Z")!)
    try expectEqual(report.tokens, 292_725, "multiple normal deltas and a scalar-only last usage should be confirmed exactly once")
    try expectEqual(report.recent30MinuteTokens, 292_725, "cached input is a subset of input and must not be added again")
    try expectEqual(report.pendingTokens, 0, "valid component breakdowns should not be quarantined")
}

func testTodayLiveCollectorMigratesV2WithoutResetAndClearsPendingNextDay() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("v2-token-migration-\(UUID().uuidString)")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = #"{"initialized":true,"day":"2026-08-26","tokens":55000000,"utcDay":"2026-08-26","utcTokens":55000000,"utcBaselineComplete":true,"updatedAt":"2026-08-26T06:00:00.000Z","fileOffsets":{},"sessionCumulativeTokens":{},"eventValidationVersion":2}"#
    try legacy.write(to: stateURL, atomically: true, encoding: .utf8)
    let formatter = ISO8601DateFormatter()
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    let migrated = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T06:01:00Z")!)
    try expectEqual(migrated.tokens, 55_000_000, "v2 migration must preserve the manually repaired confirmed counter")
    try expectEqual(migrated.counterVersion, 2, "same-day v2 state must not gain authority to overwrite a manual v3 repair")
    try expectEqual(migrated.validationVersion, 6, "same-day v2 state must advertise parser capability separately")
    try expectEqual(migrated.pendingTokens, 0, "migration starts a fresh pending ledger without rescanning history")
    try expect((try String(contentsOf: stateURL, encoding: .utf8)).contains(#""eventValidationVersion":6"#), "validation migration should be durable")

    let sessions = root.appendingPathComponent("codex/sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let file = sessions.appendingPathComponent("rollout-2026-08-26T14-02-00-99999999-9999-9999-9999-999999999999.jsonl")
    let rows = [
        #"{"type":"event_msg","timestamp":"2026-08-26T06:02:30.000Z","payload":{"type":"token_count","info":{"model_context_window":258400,"last_token_usage":{"total_tokens":1500000000},"total_token_usage":{"total_tokens":1500000000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T06:03:00.000Z","payload":{"type":"token_count","info":{"model_context_window":10000000,"last_token_usage":{"total_tokens":5000000},"total_token_usage":{"total_tokens":1505000000}}}}"#,
    ].joined(separator: "\n") + "\n"
    try rows.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: formatter.date(from: "2026-08-26T06:03:30Z")!], ofItemAtPath: file.path)
    let guarded = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T06:04:00Z")!)
    try expectEqual(guarded.counterVersion, 2, "validated tails must not upgrade a legacy same-day counter's replacement authority")
    try expectEqual(guarded.validationVersion, 6, "validated tails keep advertising current isolation")
    try expectEqual(guarded.tokens, 60_000_000, "valid work after migration should continue from the preserved counter")
    try expectEqual(guarded.pendingTokens, 1_500_000_000, "same-day migrated state should quarantine an overflow anomaly")
    try expectEqual(guarded.recent30MinuteTokens, 5_000_000, "same-day migrated state should report only confirmed recent usage")

    let nextDay = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-27T06:01:00Z")!)
    try expectEqual(nextDay.tokens, 0, "confirmed local usage resets on the next calendar day")
    try expectEqual(nextDay.counterVersion, 4, "a fresh day may begin the validated v4 protocol")
    try expectEqual(nextDay.validationVersion, 6, "a fresh day retains the current isolation capability")
    try expectEqual(nextDay.pendingTokens, 0, "pending usage resets on the next calendar day")
    try expectEqual(nextDay.anomalyCount, 0, "anomaly count resets on the next calendar day")
}

func testTodayLiveCollectorBaselinesCopiedHistoryInNewFork() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("copied-fork-tail-\(UUID().uuidString)")
    let sessions = root.appendingPathComponent("codex/sessions")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let formatter = ISO8601DateFormatter()
    let baseline = formatter.date(from: "2026-08-26T06:00:00Z")!
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    _ = collector.collect(codexHome: root.appendingPathComponent("codex"), now: baseline)

    // Filename creation time is 14:10 domestic time / 06:10Z. The first two
    // structurally valid rows are copied history; only the post-fork row is new.
    let file = sessions.appendingPathComponent("rollout-2026-08-26T14-10-00-88888888-8888-8888-8888-888888888888.jsonl")
    let rows = [
        #"{"type":"event_msg","timestamp":"2026-08-26T05:00:00.000Z","payload":{"type":"token_count","info":{"model_context_window":300000,"last_token_usage":{"total_tokens":100000},"total_token_usage":{"total_tokens":100000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T05:01:00.000Z","payload":{"type":"token_count","info":{"model_context_window":300000,"last_token_usage":{"total_tokens":100000},"total_token_usage":{"total_tokens":200000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T06:11:00.000Z","payload":{"type":"token_count","info":{"model_context_window":300000,"last_token_usage":{"total_tokens":100000},"total_token_usage":{"total_tokens":300000}}}}"#,
    ].joined(separator: "\n") + "\n"
    try rows.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: formatter.date(from: "2026-08-26T06:11:30Z")!], ofItemAtPath: file.path)

    let report = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T06:12:00Z")!)
    try expectEqual(report.tokens, 100_000, "a new fork should baseline copied history and count only its new turn")
    try expectEqual(report.pendingTokens, 0, "valid copied history should be baselined rather than mislabeled anomalous")
    try expectEqual(report.recent30MinuteTokens, 100_000, "only post-fork work belongs in the recent window")
}

func testTodayLiveCollectorExcludesImportedTurnsAcrossPolls() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("import-token-\(UUID().uuidString)")
    let home = root.appendingPathComponent("codex")
    let sessions = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let collector = TodayCodexUsageCollector(stateURL: root.appendingPathComponent("state.json"))
    let now = ISO8601DateFormatter().date(from: "2026-10-18T08:00:00Z")!
    _ = collector.collect(codexHome: home, now: now)
    let file = sessions.appendingPathComponent("rollout-2026-10-18T16-00-00-11111111-1111-1111-1111-111111111111.jsonl")
    func append(_ rows: String, seconds: Double) throws {
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: Data((rows + "\n").utf8)); try handle.close()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(seconds)], ofItemAtPath: file.path)
    }
    try append(#"{"type":"event_msg","timestamp":"2026-10-18T08:00:01Z","payload":{"type":"task_started","turn_id":"external-import-turn-1"}}"#, seconds: 1)
    _ = collector.collect(codexHome: home, now: now.addingTimeInterval(1))
    try append(#"{"type":"event_msg","timestamp":"2026-10-18T08:00:02Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":39017},"total_token_usage":{"total_tokens":39017}}}}"#, seconds: 2)
    let imported = collector.collect(codexHome: home, now: now.addingTimeInterval(2))
    try expectEqual(imported.tokens, 0, "imported usage must not count, even when its marker was read in an earlier poll")
    try expectEqual(imported.pendingTokens, 0, "imported history is not anomalous current usage")
    try append(#"{"type":"event_msg","timestamp":"2026-10-18T08:00:03Z","payload":{"type":"task_complete","turn_id":"external-import-turn-1"}}"# + "\n" + #"{"type":"event_msg","timestamp":"2026-10-18T08:00:04Z","payload":{"type":"task_started","turn_id":"real-turn-1"}}"# + "\n" + #"{"type":"event_msg","timestamp":"2026-10-18T08:00:05Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":100},"total_token_usage":{"total_tokens":39117}}}}"#, seconds: 5)
    let genuine = collector.collect(codexHome: home, now: now.addingTimeInterval(5))
    try expectEqual(genuine.tokens, 100, "a genuine continuation counts only the increment after the imported baseline")
    try append(#"{"type":"token_usage_record","timestamp":"2026-10-18T08:00:06Z","payload":{"usage":{"total_tokens":50},"thread_token_usage":{"total_tokens":39167}}}"#, seconds: 6)
    try expectEqual(collector.collect(codexHome: home, now: now.addingTimeInterval(6)).tokens, 100, "alternate cumulative counters never modify legacy accounting")
    try append(#"{"type":"event_msg","timestamp":"2026-10-18T08:00:07Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":50},"total_token_usage":{"total_tokens":39167}}}}"#, seconds: 7)
    try expectEqual(collector.collect(codexHome: home, now: now.addingTimeInterval(7)).tokens, 150, "legacy echo in the next poll is not counted twice")
    try append(#"{"type":"token_usage_record","timestamp":"2026-10-18T08:00:08Z","payload":{"usage":{"input_tokens":10,"output_tokens":5,"total_tokens":50},"thread_token_usage":{"total_tokens":39217}}}"#, seconds: 8)
    let invalid = collector.collect(codexHome: home, now: now.addingTimeInterval(8))
    try expectEqual(invalid.tokens, 150, "new-format invalid components cannot enter confirmed usage")
    try expectEqual(invalid.pendingTokens, 0, "alternate records cannot manufacture a quarantine")
    try append(#"{"type":"token_usage_record","timestamp":"2026-10-18T08:00:09Z","payload":{"usage":{"total_tokens":100},"thread_token_usage":{"total_tokens":40000}}}"# + "\n" + #"{"type":"event_msg","timestamp":"2026-10-18T08:00:10Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":100},"total_token_usage":{"total_tokens":39267}}}}"#, seconds: 10)
    // Reproduce the exact persisted quarantine produced by 1.2.145.
    let stateFile = root.appendingPathComponent("state.json")
    var stored = try JSONSerialization.jsonObject(with: Data(contentsOf: stateFile)) as! [String: Any]
    stored.removeValue(forKey: "repairedMixedCounters")
    stored["pendingTokens"] = 933; stored["anomalyCount"] = 2
    let length = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! NSNumber).intValue
    stored["fileOffsets"] = (stored["fileOffsets"] as! [String: Int]).mapValues { _ in length }
    try JSONSerialization.data(withJSONObject: stored).write(to: stateFile)
    let audit = TokenCollectionAudit(root: root.appendingPathComponent("token-audit"))
    let key = TokenCollectionAudit.hash("11111111-1111-1111-1111-111111111111")
    for (stamp, total, delta) in [("2026-10-18T08:00:09.000Z", 40000, 833), ("2026-10-18T08:00:10.000Z", 39267, 100)] {
        var r = TokenCollectionAudit.Record(source: "native_user", kind: "pending", reason: "invalid_event", key: key, eventAt: stamp, values: ["delta": delta], now: now.addingTimeInterval(10))
        r.version = "1.2.145"; r.eventKey = TokenCollectionAudit.hash("native|\(key)|\(total)|\(stamp)")
        try expect(audit.append([r], now: now.addingTimeInterval(10)), "repair evidence saved")
    }
    let repaired = collector.collect(codexHome: home, now: now.addingTimeInterval(11))
    try expectEqual(repaired.tokens, 250, "only the verified legacy increment is recovered")
    try expectEqual(repaired.pendingTokens, 0, "mixed-counter phantom quarantine removed")
    try expectEqual(repaired.validationVersion, 6, "server can resolve a repaired quarantine")
    try expectEqual(collector.collect(codexHome: home, now: now.addingTimeInterval(12)).tokens, 250, "repair is idempotent")
}

func testCompactionRequestCountsOnlyWithUnchangedLegacyTotal() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("compact-token-\(UUID().uuidString)")
    let home = root.appendingPathComponent("codex"), state = root.appendingPathComponent("state.json")
    let sessions = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = ISO8601DateFormatter().date(from: "2026-10-19T08:00:00Z")!
    let file = sessions.appendingPathComponent("rollout-2026-10-19T16-00-00-11111111-1111-1111-1111-111111111111.jsonl")
    let collector = TodayCodexUsageCollector(stateURL: state)
    _ = collector.collect(codexHome: home, now: now)
    func append(_ row: String, _ seconds: Double) throws -> TodayLiveUsageReport {
        if !FileManager.default.fileExists(atPath: file.path) { try Data().write(to: file) }
        let h = try FileHandle(forWritingTo: file); try h.seekToEnd(); try h.write(contentsOf: Data((row + "\n").utf8)); try h.close()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(seconds)], ofItemAtPath: file.path)
        return collector.collect(codexHome: home, now: now.addingTimeInterval(seconds))
    }
    _ = try append(#"{"type":"event_msg","timestamp":"2026-10-19T08:00:01Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":100},"total_token_usage":{"total_tokens":100}}}}"#, 1)
    let request = #"{"type":"token_usage_record","timestamp":"2026-10-19T08:00:02Z","payload":{"response_id":"request-1","usage":{"input_tokens":30,"cached_input_tokens":20,"output_tokens":10,"total_tokens":40},"thread_token_usage":{"total_tokens":9000}}}"#
    try expectEqual(try append(request, 2).tokens, 100, "normal alternate record alone never changes counters")
    _ = try append(#"{"type":"compacted","timestamp":"2026-10-19T08:00:03Z","payload":{}}"#, 3)
    let echo = #"{"type":"event_msg","timestamp":"2026-10-19T08:00:03.010Z","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":100},"total_token_usage":{"total_tokens":100}}}}"#
    try expectEqual(try append(echo, 4).tokens, 140, "compaction request survives separate polls and counts when legacy total did not move")
    try expectEqual(collector.collect(codexHome: home, now: now.addingTimeInterval(5)).tokens, 140, "polling never repeats compaction")
    // Reproduce an old client which observed the duplicate but ignored its compaction request.
    var old = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as! [String: Any]
    old["tokens"] = 100; old["utcTokens"] = 100; old.removeValue(forKey: "repairedCompactionReceipts")
    try JSONSerialization.data(withJSONObject: old).write(to: state)
    let journal = root.appendingPathComponent("token-audit/2026-10-19.jsonl")
    let original = try String(contentsOf: journal, encoding: .utf8).split(separator: "\n")
    // Remove only the new compaction increment from the fixture journal, preserving the duplicate evidence.
    let legacy = original.filter { line in
        let r = try? JSONDecoder().decode(TokenCollectionAudit.Record.self, from: Data(line.utf8))
        return !(r?.kind == "increment" && r?.values["previous"] == r?.values["cumulative"] && (r?.values["delta"] ?? 0) > 0)
    }
    try Data((legacy.joined(separator: "\n") + "\n").utf8).write(to: journal)
    try expectEqual(collector.collect(codexHome: home, now: now.addingTimeInterval(6)).tokens, 140, "repair requires original request, compaction and recorded duplicate")
    try expect(FileManager.default.fileExists(atPath: state.appendingPathExtension("before-compaction-repair").path), "repair backs up the old state")
    try expectEqual(collector.collect(codexHome: home, now: now.addingTimeInterval(7)).tokens, 140, "repair is idempotent")
    try expectEqual(try append(request + "\n" + #"{"type":"compacted","timestamp":"2026-10-19T08:00:03Z","payload":{}}"# + "\n" + echo, 7).tokens, 140, "repeated request IDs cannot count compression twice")
    let ordinary = request.replacingOccurrences(of: "08:00:02", with: "08:00:08").replacingOccurrences(of: "request-1", with: "request-2")
    _ = try append(ordinary, 8)
    _ = try append(#"{"type":"compacted","timestamp":"2026-10-19T08:00:08Z","payload":{}}"#, 8)
    let advanced = echo.replacingOccurrences(of: "08:00:03", with: "08:00:09").replacingOccurrences(of: "\"total_tokens\":100", with: "\"total_tokens\":140").replacingOccurrences(of: "\"last_token_usage\":{\"total_tokens\":140}", with: "\"last_token_usage\":{\"total_tokens\":40}")
    try expectEqual(try append(advanced, 9).tokens, 180, "ordinary requests continue using legacy increments exactly once")
}

func testTodayLiveCollectorFutureTimestampDoesNotPoisonEarlierValidWork() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("future-token-tail-\(UUID().uuidString)")
    let sessions = root.appendingPathComponent("codex/sessions")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-08-26T07-00-00-77777777-7777-7777-7777-777777777777.jsonl")
    try "{\"type\":\"session_meta\",\"payload\":{}}\n".write(to: file, atomically: true, encoding: .utf8)
    let formatter = ISO8601DateFormatter()
    let baseline = formatter.date(from: "2026-08-26T07:00:00Z")!
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    _ = collector.collect(codexHome: root.appendingPathComponent("codex"), now: baseline)
    let rows = [
        #"{"type":"event_msg","timestamp":"2026-08-26T08:00:00.000Z","payload":{"type":"token_count","info":{"model_context_window":10000000,"last_token_usage":{"total_tokens":5000000},"total_token_usage":{"total_tokens":5000000}}}}"#,
        #"{"type":"event_msg","timestamp":"2026-08-26T07:01:00.000Z","payload":{"type":"token_count","info":{"model_context_window":10000000,"last_token_usage":{"total_tokens":5000000},"total_token_usage":{"total_tokens":10000000}}}}"#,
    ].joined(separator: "\n") + "\n"
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(rows.utf8))
    try handle.close()
    let report = collector.collect(codexHome: root.appendingPathComponent("codex"), now: formatter.date(from: "2026-08-26T07:02:00Z")!)
    try expectEqual(report.tokens, 5_000_000, "an out-of-order valid timestamp should still be counted")
    try expectEqual(report.pendingTokens, 5_000_000, "a far-future event should be quarantined")
    try expectEqual(report.recent30MinuteTokens, 5_000_000, "a future anomaly must not poison the current confirmed window")
}

func testTodayLiveCollectorSplitsLocalAndUTCDayAtSettlementBoundary() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = root.appendingPathComponent("codex/sessions/2026/08/25")
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let file = sessions.appendingPathComponent("rollout-2026-08-25T07-58-00-22222222-2222-2222-2222-222222222222.jsonl")
    try "{\"type\":\"session_meta\",\"payload\":{}}\n".write(to: file, atomically: true, encoding: .utf8)
    let formatter = ISO8601DateFormatter()
    let baselineTime = formatter.date(from: "2026-08-24T23:58:00Z")!
    try FileManager.default.setAttributes([.modificationDate: baselineTime], ofItemAtPath: file.path)
    let collector = TodayCodexUsageCollector(stateURL: stateURL)
    _ = collector.collect(codexHome: root.appendingPathComponent("codex"), now: baselineTime)

    let lines = [
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-08-24T23:59:00.000Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"total_tokens\":40},\"total_token_usage\":{\"total_tokens\":100}}}}",
        "{\"type\":\"event_msg\",\"timestamp\":\"2026-08-25T00:01:00.000Z\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"total_tokens\":60},\"total_token_usage\":{\"total_tokens\":160}}}}",
    ].joined(separator: "\n") + "\n"
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(lines.utf8))
    try handle.close()
    let collectedAt = formatter.date(from: "2026-08-25T00:02:00Z")!
    try FileManager.default.setAttributes([.modificationDate: collectedAt], ofItemAtPath: file.path)

    let report = collector.collect(codexHome: root.appendingPathComponent("codex"), now: collectedAt)
    try expectEqual(report.day, "2026-08-25", "local calendar day should remain unchanged across the settlement boundary")
    try expectEqual(report.tokens, 100, "local-day total should include usage on both sides of the boundary")
    try expectEqual(report.utcDay, "2026-08-25", "UTC settlement day should roll over independently")
    try expectEqual(report.utcTokens, 60, "UTC continuation should include only usage after its own rollover")
}

func testTodayLiveCollectorDoesNotTrustLegacyMidDayStateAsUTCBaseline() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let stateURL = root.appendingPathComponent("state/today-live.json")
    try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("codex/sessions"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacyState = """
    {"initialized":true,"day":"2026-08-25","tokens":75,"updatedAt":"2026-08-25T02:59:00.000Z","fileOffsets":{},"sessionCumulativeTokens":{"stale-session":123}}
    """
    try legacyState.write(to: stateURL, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-08-25T03:00:00Z")!

    let report = TodayCodexUsageCollector(stateURL: stateURL).collect(
        codexHome: root.appendingPathComponent("codex"),
        now: now
    )
    try expectEqual(report.tokens, 75, "legacy local-day usage should survive migration")
    try expectEqual(report.utcDay, nil, "legacy state must not invent a complete UTC-day baseline")
    try expectEqual(report.utcTokens, nil, "legacy state must wait for a real rollover before reporting UTC usage")
    try expect(!(try String(contentsOf: stateURL, encoding: .utf8)).contains("stale-session"), "inactive cumulative sessions should be pruned from collector state")
}

func testGrindHistoryIncrementalCollectorBackfillsThirtyDaysOnce() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let sessions = root.appendingPathComponent("codex/sessions/2026/08/23")
    let stateURL = root.appendingPathComponent("state/grind-live.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-08-23T10-00-00-11111111-1111-1111-1111-111111111111.jsonl")
    try (#"{"timestamp":"2026-08-23T02:00:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"历史输入"}]}}"# + "\n").write(to: file, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-08-23T08:00:00Z")!
    let collector = CodexGrindHistoryCollector()
    let baseline = collector.collectIncremental(codexHome: root.appendingPathComponent("codex"), now: now, stateURL: stateURL)
    try expectEqual(baseline.legacyUnknownSessions.first?.dayTurnCount, 1, "first install should backfill recent human-input timestamps")
    try expect(!(try String(contentsOf: stateURL, encoding: .utf8)).contains("历史输入"), "grind backfill state must never retain conversation text")
    collector.acknowledgeUploaded(stateURL: stateURL)
    let appended = #"{"timestamp":"2026-08-23T08:01:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"更新后的输入"}]}}"#
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(("\n" + appended + "\n").utf8))
    try handle.close()
    let updated = collector.collectIncremental(codexHome: root.appendingPathComponent("codex"), now: now.addingTimeInterval(60), stateURL: stateURL)
    try expectEqual(updated.legacyUnknownSessions.first?.dayTurnCount, 1, "incremental interaction collector should count only appended turns")
    collector.acknowledgeUploaded(stateURL: stateURL)
    let stateInode = try FileManager.default.attributesOfItem(atPath: stateURL.path)[.systemFileNumber] as? NSNumber
    let unchanged = collector.collectIncremental(codexHome: root.appendingPathComponent("codex"), now: now.addingTimeInterval(120), stateURL: stateURL)
    let unchangedStateInode = try FileManager.default.attributesOfItem(atPath: stateURL.path)[.systemFileNumber] as? NSNumber
    try expect(unchanged.legacyUnknownSessions.isEmpty, "incremental interaction collector must not rescan unchanged files")
    try expectEqual(unchangedStateInode, stateInode, "unchanged interaction tails should not rewrite collector state")
}

func testGrindIncrementalDrainsMoreThanSixteenNewFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-drain-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions/2026/08/25")
    let stateURL = root.appendingPathComponent("state/grind.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = ISO8601DateFormatter().date(from: "2026-08-25T08:00:00Z")!
    let collector = CodexGrindHistoryCollector()
    _ = collector.collectIncremental(codexHome: codexHome, now: now, stateURL: stateURL)
    collector.acknowledgeUploaded(stateURL: stateURL)

    for index in 0..<20 {
        let id = String(format: "00000000-0000-0000-0000-%012d", index)
        let file = sessions.appendingPathComponent("rollout-2026-08-25T16-00-00-\(id).jsonl")
        let event = #"{"timestamp":"2026-08-25T08:00:\#(String(format: "%02d", index)).000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"输入\#(index)"}]}}"#
        try (event + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    }

    let first = collector.collectIncremental(codexHome: codexHome, now: now.addingTimeInterval(60), stateURL: stateURL)
    collector.acknowledgeUploaded(stateURL: stateURL)
    let second = collector.collectIncremental(codexHome: codexHome, now: now.addingTimeInterval(120), stateURL: stateURL)
    let drained = Set((first.legacyUnknownSessions + second.legacyUnknownSessions).map(\.sessionId))
    try expectEqual(first.legacyUnknownSessions.count, 16, "one bounded sync should process at most sixteen changed rollout files")
    try expectEqual(second.legacyUnknownSessions.count, 4, "the next sync must drain the remaining registered offsets")
    try expectEqual(drained.count, 20, "advancing global freshness must never baseline pending files at EOF")
}

func testGrindIncrementalReReadsTruncatedReplacement() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-truncate-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions")
    let stateURL = root.appendingPathComponent("state/grind.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-08-25T16-00-00-88888888-8888-8888-8888-888888888888.jsonl")
    try (String(repeating: "x", count: 8_192) + "\n").write(to: file, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-08-25T08:00:00Z")!
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    let collector = CodexGrindHistoryCollector()
    _ = collector.collectIncremental(codexHome: codexHome, now: now, stateURL: stateURL)
    collector.acknowledgeUploaded(stateURL: stateURL)

    let replacement = #"{"timestamp":"2026-08-25T08:01:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"截断替换后的完整输入"}]}}"# + "\n"
    try replacement.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: file.path)
    let report = collector.collectIncremental(
        codexHome: codexHome,
        now: now.addingTimeInterval(60),
        stateURL: stateURL
    )
    try expectEqual(report.legacyUnknownSessions.first?.dayTurnCount, 1, "a smaller replacement file must invalidate and restart its old byte offset")
}

func testGrindMigratesLegacyPathCursorAfterArchiveMove() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-legacy-move-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let archived = codexHome.appendingPathComponent("archived_sessions")
    let stateURL = root.appendingPathComponent("state/grind.json")
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let filename = "rollout-2026-08-25T16-00-00-99999999-9999-9999-9999-999999999999.jsonl"
    let file = archived.appendingPathComponent(filename)
    let event = #"{"timestamp":"2026-08-25T08:01:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"升级前已归档"}]}}"# + "\n"
    try event.write(to: file, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-08-25T08:02:00Z")!
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
    let oldLivePath = codexHome.appendingPathComponent("sessions/2026/08/25/\(filename)").path
    let legacyState: [String: Any] = [
        "initialized": true,
        "updatedAt": "2026-08-25T08:00:00.000Z",
        "fileOffsets": [oldLivePath: 0],
    ]
    try JSONSerialization.data(withJSONObject: legacyState).write(to: stateURL, options: [.atomic])

    let report = CodexGrindHistoryCollector().collectIncremental(
        codexHome: codexHome,
        now: now,
        stateURL: stateURL
    )
    try expectEqual(report.legacyUnknownSessions.first?.dayTurnCount, 1, "a legacy live-path cursor should migrate by rollout basename after archiving")
    let migrated = try String(contentsOf: stateURL, encoding: .utf8)
    try expect(!migrated.contains(oldLivePath), "the migrated state should discard its obsolete absolute path key")
    try expect(migrated.contains(filename), "the migrated state should persist the stable rollout key")
}

func testTailCollectorsPreservePartialRowsAcrossArchiveMove() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tail-move-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions/2026/08/25")
    let archived = codexHome.appendingPathComponent("archived_sessions")
    let grindState = root.appendingPathComponent("state/grind.json")
    let todayState = root.appendingPathComponent("state/today.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = ISO8601DateFormatter().date(from: "2026-08-25T03:00:00Z")!

    let grindName = "rollout-2026-08-25T11-00-00-33333333-3333-3333-3333-333333333333.jsonl"
    var grindFile = sessions.appendingPathComponent(grindName)
    try Data().write(to: grindFile)
    let grind = CodexGrindHistoryCollector()
    _ = grind.collectIncremental(codexHome: codexHome, now: now, stateURL: grindState)
    grind.acknowledgeUploaded(stateURL: grindState)
    let interaction = #"{"timestamp":"2026-08-25T03:01:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"半行完成"}]}}"#
    try interaction.write(to: grindFile, atomically: false, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: grindFile.path)
    try expect(grind.collectIncremental(codexHome: codexHome, now: now.addingTimeInterval(60), stateURL: grindState).legacyUnknownSessions.isEmpty, "an EOF partial interaction row must wait for its newline")
    let movedGrind = archived.appendingPathComponent(grindName)
    try FileManager.default.moveItem(at: grindFile, to: movedGrind)
    grindFile = movedGrind
    let grindHandle = try FileHandle(forWritingTo: grindFile)
    try grindHandle.seekToEnd()
    try grindHandle.write(contentsOf: Data("\n".utf8))
    try grindHandle.close()
    let completed = grind.collectIncremental(codexHome: codexHome, now: now.addingTimeInterval(120), stateURL: grindState)
    try expectEqual(completed.legacyUnknownSessions.first?.dayTurnCount, 1, "a stable rollout key must resume the partial row after archiving")
    grind.acknowledgeUploaded(stateURL: grindState)
    try expect(grind.collectIncremental(codexHome: codexHome, now: now.addingTimeInterval(180), stateURL: grindState).legacyUnknownSessions.isEmpty, "the completed moved row must not be counted twice")

    let tokenName = "rollout-2026-08-25T11-10-00-44444444-4444-4444-4444-444444444444.jsonl"
    var tokenFile = sessions.appendingPathComponent(tokenName)
    try Data().write(to: tokenFile)
    let today = TodayCodexUsageCollector(stateURL: todayState)
    _ = today.collect(codexHome: codexHome, now: now)
    let token = #"{"timestamp":"2026-08-25T03:02:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":33},"total_token_usage":{"total_tokens":133}}}}"#
    try token.write(to: tokenFile, atomically: false, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(120)], ofItemAtPath: tokenFile.path)
    try expectEqual(today.collect(codexHome: codexHome, now: now.addingTimeInterval(120)).tokens, 0, "an EOF partial token row must not advance its offset")
    let movedToken = archived.appendingPathComponent(tokenName)
    try FileManager.default.moveItem(at: tokenFile, to: movedToken)
    tokenFile = movedToken
    let tokenHandle = try FileHandle(forWritingTo: tokenFile)
    try tokenHandle.seekToEnd()
    try tokenHandle.write(contentsOf: Data("\n".utf8))
    try tokenHandle.close()
    let tokenReport = today.collect(codexHome: codexHome, now: now.addingTimeInterval(180))
    try expectEqual(tokenReport.tokens, 33, "today usage must continue a partial row after sessions-to-archive movement")
    try expectEqual(today.collect(codexHome: codexHome, now: now.addingTimeInterval(240)).tokens, 33, "the moved token row must remain idempotent")
}

func testCollectorsReadSessionFirstDiscoveredAfterArchiving() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("new-archived-session-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions")
    let archived = codexHome.appendingPathComponent("archived_sessions")
    let grindState = root.appendingPathComponent("state/grind.json")
    let todayState = root.appendingPathComponent("state/today.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = ISO8601DateFormatter().date(from: "2026-08-25T03:00:00Z")!
    let grind = CodexGrindHistoryCollector()
    let today = TodayCodexUsageCollector(stateURL: todayState)
    _ = grind.collectIncremental(codexHome: codexHome, now: now, stateURL: grindState)
    grind.acknowledgeUploaded(stateURL: grindState)
    _ = today.collect(codexHome: codexHome, now: now)

    let file = archived.appendingPathComponent(
        "rollout-2026-08-25T11-01-00-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl"
    )
    let rows = [
        #"{"timestamp":"2026-08-25T03:01:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"短会话输入"}]}}"#,
        #"{"timestamp":"2026-08-25T03:01:30.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"total_tokens":42},"total_token_usage":{"total_tokens":142}}}}"#,
    ].joined(separator: "\n") + "\n"
    try rows.write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(90)], ofItemAtPath: file.path)

    let grindReport = grind.collectIncremental(
        codexHome: codexHome,
        now: now.addingTimeInterval(120),
        stateURL: grindState
    )
    let todayReport = today.collect(codexHome: codexHome, now: now.addingTimeInterval(120))
    try expectEqual(grindReport.legacyUnknownSessions.first?.dayTurnCount, 1, "a session created and archived between polls must still contribute work activity")
    try expectEqual(todayReport.tokens, 42, "a session first discovered in archived_sessions must still contribute today's tokens")
}

func testGrindOversizedRowDoesNotBlockNewerEvents() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-oversized-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions")
    let stateURL = root.appendingPathComponent("state/grind.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-08-25T12-00-00-55555555-5555-5555-5555-555555555555.jsonl")
    try Data().write(to: file)
    let now = ISO8601DateFormatter().date(from: "2026-08-25T04:00:00Z")!
    let collector = CodexGrindHistoryCollector()
    _ = collector.collectIncremental(codexHome: codexHome, now: now, stateURL: stateURL)
    collector.acknowledgeUploaded(stateURL: stateURL)
    let event = #"{"timestamp":"2026-08-25T04:01:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"超大行后的正常输入"}]}}"#
    try (String(repeating: "x", count: 300_000) + "\n" + event + "\n").write(
        to: file, atomically: false, encoding: .utf8
    )
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(60)], ofItemAtPath: file.path)
    try expect(collector.collectIncremental(codexHome: codexHome, now: now.addingTimeInterval(60), stateURL: stateURL).legacyUnknownSessions.isEmpty, "the first bounded chunk may skip an oversized row")
    let resumed = collector.collectIncremental(codexHome: codexHome, now: now.addingTimeInterval(120), stateURL: stateURL)
    try expectEqual(resumed.legacyUnknownSessions.first?.dayTurnCount, 1, "a skipped oversized row must not block later complete JSONL events")
}

func testGrindReReadsSameSizeAtomicReplacement() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-replace-\(UUID().uuidString)")
    let home = root.appendingPathComponent("codex")
    let sessions = home.appendingPathComponent("sessions")
    let stateURL = root.appendingPathComponent("grind.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-09-30T08-00-00-11111111-1111-1111-1111-111111111111.jsonl")
    let first = #"{"timestamp":"2026-09-30T16:23:58.010Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"本人指令"}]}}"# + "\n"
    let later = first.replacingOccurrences(of: "16:23:58.010", with: "17:26:00.000")
    try expectEqual(first.utf8.count, later.utf8.count, "replacement fixture must preserve size")
    try first.write(to: file, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-09-30T17:30:00Z")!
    let collector = CodexGrindHistoryCollector()
    _ = collector.collectIncremental(codexHome: home, now: now, stateURL: stateURL)
    collector.acknowledgeUploaded(stateURL: stateURL)
    try later.write(to: file, atomically: true, encoding: .utf8)
    let changed = collector.collectIncremental(codexHome: home, now: now.addingTimeInterval(60), stateURL: stateURL)
    try expectEqual(changed.legacyUnknownSessions.first?.lastNightUserAt, "2026-09-30T17:26:00.000Z", "a replacement with unchanged size must not inherit the previous file's EOF")
    try expectEqual(changed.legacyUnknownHistory.first?.grindDay, "2026-09-30", "01:26 local belongs to the previous workday")
    collector.acknowledgeUploaded(stateURL: stateURL)
    let repeated = collector.collectIncremental(codexHome: home, now: now.addingTimeInterval(120), stateURL: stateURL)
    try expect(repeated.legacyUnknownSessions.isEmpty, "an unchanged replacement must not replay after acknowledgement")
}

func testGrindRecoversLargeHumanInputAcrossReadChunks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-large-human-\(UUID().uuidString)")
    let home = root.appendingPathComponent("codex")
    let sessions = home.appendingPathComponent("sessions")
    let stateURL = root.appendingPathComponent("grind.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-09-30T08-00-00-22222222-2222-2222-2222-222222222222.jsonl")
    try Data().write(to: file)
    let now = ISO8601DateFormatter().date(from: "2026-09-30T17:30:00Z")!
    let collector = CodexGrindHistoryCollector()
    _ = collector.collectIncremental(codexHome: home, now: now, stateURL: stateURL)
    collector.acknowledgeUploaded(stateURL: stateURL)
    let row = #"{"timestamp":"2026-09-30T17:26:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"PRIVATE-LARGE-"# + String(repeating: "x", count: 300_000) + #""}]}}"# + "\n"
    try row.write(to: file, atomically: false, encoding: .utf8)
    let first = collector.collectIncremental(codexHome: home, now: now, stateURL: stateURL)
    try expect(first.legacyUnknownSessions.isEmpty, "the first bounded read must wait for the complete large row")
    let resumed = collector.collectIncremental(codexHome: home, now: now.addingTimeInterval(60), stateURL: stateURL)
    try expectEqual(resumed.legacyUnknownSessions.first?.lastNightUserAt, "2026-09-30T17:26:00.000Z", "a valid human input spanning chunks must not be discarded")
    try expect(!(try String(contentsOf: stateURL, encoding: .utf8)).contains("PRIVATE-LARGE"), "chunk recovery state must contain offsets, never message text")
    collector.acknowledgeUploaded(stateURL: stateURL)
    try expect(collector.collectIncremental(codexHome: home, now: now.addingTimeInterval(120), stateURL: stateURL).legacyUnknownSessions.isEmpty, "recovery must not replay acknowledged inputs")
}

func testGrindExcludesWhitespaceFormattedSubagentMetadata() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("grind-subagent-\(UUID().uuidString)")
    let home = root.appendingPathComponent("codex")
    let sessions = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-2026-09-30T08-00-00-33333333-3333-3333-3333-333333333333.jsonl")
    let rows = [
        #"{"timestamp": "2026-09-30T17:25:00Z", "type": "session_meta", "payload": {"source": {"subagent": {"thread_spawn": {"parent_thread_id": "private"}}}}}"#,
        #"{"timestamp":"2026-09-30T17:26:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"自动委派的子任务"}]}}"#,
    ]
    try (rows.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    let now = ISO8601DateFormatter().date(from: "2026-09-30T17:30:00Z")!
    let collector = CodexGrindHistoryCollector()
    try expect(collector.collectDetailed(codexHome: home, now: now).sessions.isEmpty, "subagent exclusion must parse metadata independent of JSON whitespace")
    let incremental = collector.collectIncremental(codexHome: home, now: now, stateURL: root.appendingPathComponent("grind.json"))
    try expect(incremental.sessions.isEmpty, "initial backfill must not count delegated user-role content")
}

func testGrindDiagnosticMetadataRecovery() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostic-\(UUID().uuidString)")
    let sessions = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let times = (0..<13).map { String(format: "2026-09-30T16:%02d:32Z", 30 + $0) } + ["2026-09-30T17:04:39Z", "2026-09-30T17:30:02Z"]
    var rows = [#"{"type":"session_meta","payload":{"source":"desktop"}}"#]
    for time in times {
        let row = "{\"timestamp\":\"\(time)\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"PRIVATE-CANARY\"}]}}"
        rows += [row, row]
        rows.append("{\"timestamp\":\"\(time)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"PRIVATE-CANARY\"}}")
    }
    rows += [#"{"timestamp":"2026-09-30T17:50:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"input_text","text":"PRIVATE-ASSISTANT"}]}}"#,
             #"{"timestamp":"2026-09-30T17:51:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context> injected"}]}}"#]
    try (rows.joined(separator: "\n") + "\n").write(to: sessions.appendingPathComponent("rollout-private-root.jsonl"), atomically: true, encoding: .utf8)
    for (name, source) in [("child", #"{"subagent": {"thread_spawn": {}}}"#), ("unknown", #""future-format""#)] {
        let header = "{\"type\": \"session_meta\", \"payload\": {\"source\": \(source)}}\n"
        let row = #"{"timestamp":"2026-09-30T17:59:00Z","type":"event_msg","payload":{"type":"user_message","message":"PRIVATE-OTHER"}}"# + "\n"
        try (header + row).write(to: sessions.appendingPathComponent("rollout-private-\(name).jsonl"), atomically: true, encoding: .utf8)
    }
    let report = GrindDiagnosticCollector().collect(codexHome: root)
    let eligible = report.events.filter { $0.source == "known_root" }
    try expectEqual(eligible.count, 15, "duplicate modern/legacy representations must collapse into actual root input times")
    try expectEqual(eligible.last?.at, "2026-10-01T01:30:02.000+08:00", "recover real timestamps into prior workday campaign")
    try expectEqual(report.window.businessDay, "2026-09-30", "early hours belong to previous workday")
    try expect(report.events.contains { $0.source == "subagent" } && report.events.contains { $0.source == "unknown" }, "source limitations must remain explicit")
    try expect(report.summary.coverageIncomplete, "unknown source makes evidence incomplete")
    try expect(!report.actualComputerConfirmed, "automatic collection must never forge human attestation")
    let data = try report.canonicalData()
    try expect(report.validForUpload, "bounded collector output must validate before transmission")
    var tampered = report
    tampered.events[0].at = "PRIVATE-DO-NOT-UPLOAD"
    try expect(!tampered.validForUpload, "tampered metadata must be rejected locally")
    let text = String(decoding: data, as: UTF8.self)
    try expect(!text.contains("PRIVATE") && !text.contains(root.path) && !text.contains("rollout-"), "report must contain metadata only")
    try expectEqual(report, GrindDiagnosticCollector().collect(codexHome: root), "same input produces stable report and ID")
    if let path = ProcessInfo.processInfo.environment["WANHE_TEST_DIAGNOSTIC_FIXTURE"] { try data.write(to: URL(fileURLWithPath: path)) }
}

func testGrindDiagnosticStreamingLargeFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostic-stream-\(UUID().uuidString)")
    let sessions = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let header = #"{"type":"session_meta","payload":{"id":"same-session","source":"desktop"}}"# + "\n"
    let row = #"{"timestamp":"2026-09-30T17:30:02.000Z","type":"response_item","payload":{"id":"message-one","type":"message","role":"user","content":[{"type":"input_text","text":"PRIVATE-LONG-"# + String(repeating: "x", count: 300_000) + #""}]}}"# + "\n"
    let near = #"{"timestamp":"2026-09-30T17:30:02.002Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"PRIVATE-INDEPENDENT"}]}}"# + "\n"
    let filler = Data((#"{"timestamp":"2026-10-01T13:00:00Z","type":"response_item","payload":{"role":"assistant","text":""# + String(repeating: "x", count: 65_400) + #""}}"# + "\n").utf8)
    for (i, size) in [95_552_340, 485_968_758, 945_095_358].enumerated() {
        let file = sessions.appendingPathComponent("rollout-stream-\(i).jsonl")
        let mirroredID = row.replacingOccurrences(of: "17:30:02.000Z", with: "17:30:02.001Z")
        let oversizedTool = #"{"timestamp":"2026-09-30T17:31:00Z","type":"response_item","payload":{"type":"function_call_output","output":""# + String(repeating: "x", count: 5 * 1024 * 1024) + #""}}"# + "\n"
        try autoreleasepool { try Data((header + row + row + mirroredID + near + oversizedTool).utf8).write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        _ = try handle.seekToEnd()
        while try handle.offset() < UInt64(size) { try autoreleasepool { try handle.write(contentsOf: filler) } }
        try handle.close()
    }
    let stateURL = root.appendingPathComponent("checkpoint.json")
    var report = GrindDiagnosticCollector().collect(codexHome: root, stateURL: stateURL)
    try expect(report.summary.scanLimited, "1.527GB fixture must require more than one bounded slice")
    for _ in 0..<3 {
        if !report.summary.scanLimited { break }
        report = GrindDiagnosticCollector().collect(codexHome: root, stateURL: stateURL)
    }
    let checkpoint = try String(contentsOf: stateURL, encoding: .utf8)
    try expect(!checkpoint.contains("PRIVATE") && !checkpoint.contains(root.path) && !checkpoint.contains("same-session") && !checkpoint.contains("message-one"), "checkpoint retains only hashed identities, offsets and metadata")
    try expectEqual((try FileManager.default.attributesOfItem(atPath: stateURL.path)[.posixPermissions]) as? Int, 0o600, "checkpoint must remain private")
    try expectEqual(report.events.count, 2, "stream must recover early-window events, deduplicate supported identities across mirrors, and preserve distinct millisecond events")
    try expect(!report.summary.coverageIncomplete, "complete large-file scan must not claim truncated coverage")
    try expect(report.validForUpload, "stream metadata must validate")
    let bytesLimited = GrindDiagnosticCollector(maxBytes: 100).collect(codexHome: root)
    try expect(bytesLimited.summary.scanLimited && bytesLimited.summary.coverageIncomplete, "byte budget exhaustion must remain incomplete")
    let deadlineLimited = GrindDiagnosticCollector(maxSeconds: 0).collect(codexHome: root)
    try expect(deadlineLimited.summary.scanLimited && deadlineLimited.summary.coverageIncomplete, "deadline exhaustion must remain incomplete")
    let rowLimited = GrindDiagnosticCollector(maxRowBytes: 100).collect(codexHome: root)
    try expect(rowLimited.summary.coverageIncomplete, "oversized target-window row must not disappear as complete coverage")
    if let path = ProcessInfo.processInfo.environment["WANHE_TEST_DIAGNOSTIC_FIXTURE"] { try report.canonicalData().write(to: URL(fileURLWithPath: path)) }
}

func testGrindDiagnosticQueueRetry() throws {
    let scope = "5421cd1880ea885bbbdb00fc44c76730075b09c9b4f891e3538ea73ea9e114cf"
    for (enabled, identity, expected) in [(true, scope, true), (false, scope, false), (true, "other-device", false)] {
        let data = try JSONSerialization.data(withJSONObject: ["enabled": enabled, "schema": "grind_diagnostic_v2", "classifierVersion": "human_metadata_v4_resumable_identity", "scope": identity])
        let campaign = try JSONDecoder().decode(GrindDiagnosticCampaign.self, from: data)
        try expectEqual(campaign.authorized, expected, "only server-authorized target credential may scan historical metadata")
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagnostic-queue-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = GrindDiagnosticQueue(url: root.appendingPathComponent("queue.json"))
    let report = GrindDiagnosticCollector().collect(codexHome: root)
    let pending = try queue.pending(scope: "isolated-device") { report }
    try expectEqual(pending, report, "report persisted before network attempt")
    let retried = try queue.pending(scope: "isolated-device") { fatalError("retry must reuse pending metadata") }
    try expectEqual(retried?.reportId, report.reportId, "lost acknowledgement retries the same report ID")
    let wrong = GrindDiagnosticReceipt(reportId: String(repeating: "0", count: 64), status: "received", receivedAt: "2026-10-01T18:00:00.000Z")
    try expect(!wrong.confirms(report), "foreign report receipt must not clear queue")
    let good = GrindDiagnosticReceipt(reportId: report.reportId, status: "duplicate", receivedAt: "2026-10-01T18:00:00.000Z")
    try queue.acknowledge(scope: "isolated-device", report: report, receipt: good)
    try expect(try queue.pending(scope: "isolated-device") { fatalError("acknowledged campaign must not replay") } == nil, "valid durable receipt stops replay")
}

func testClientVersionComparison() throws {
    try expectEqual(ClientVersion.compare("1.2.0", "1.1.9"), .orderedDescending, "newer client version should sort after the installed version")
    try expectEqual(ClientVersion.compare("1.0.0", "1.0.0"), .orderedSame, "equal client versions should compare equally")
    try expectEqual(ClientVersion.compare("1.0.9", "1.1.0"), .orderedAscending, "older client version should sort before the required version")
}

func testClientUpdateVerifierAcceptsReleaseSignature() throws {
    let hash = String(repeating: "a", count: 64)
    let signature = "5csOs6BaAKIG34CNd+bW/1Sb1dF6MdWPsJWddjT/uSccAuaaXGVXTe2syUHnwPQz49TExLcwKmPUgDrDggn3Dg=="
    try expect(ClientUpdateVerifier.verify(version: "1.2.3", sha256: hash, signatureBase64: signature), "release signature should validate against the embedded public key")
    try expect(!ClientUpdateVerifier.verify(version: "1.2.4", sha256: hash, signatureBase64: signature), "changing the release version should invalidate the signature")
}

func testClientUpdateManifestDefaultsToFiveMinutes() throws {
    let manifest = ClientUpdateManifest(
        enabled: true,
        updateAvailable: false,
        currentVersion: "1.2.30",
        latestVersion: "1.2.30",
        mandatory: false,
        rolloutEligible: true,
        rolloutPercentage: 100
    )
    try expectEqual(manifest.checkAfterSeconds, 300, "client update checks should default to five minutes")
}

func testUpdateLedgerBacksOffFailingVersion() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-update-ledger-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let ledger = UpdateLedger(url: root.appendingPathComponent("update-attempts.json"))
    let start = Date(timeIntervalSince1970: 1_780_000_000)

    try expect(ledger.waitBefore(retrying: "1.2.80", now: start) == nil, "a version with no history should be attempted immediately")

    ledger.recordFailure(version: "1.2.80", now: start)
    try expectEqual(ledger.waitBefore(retrying: "1.2.80", now: start.addingTimeInterval(60)) ?? 0, 240, "the first failure should hold the retry for five minutes")
    try expect(ledger.waitBefore(retrying: "1.2.80", now: start.addingTimeInterval(300)) == nil, "the retry should open once the backoff elapses")
    try expect(ledger.waitBefore(retrying: "1.2.81", now: start) == nil, "a different version must not inherit the backoff")

    // The second failure moves to the 15 minute step instead of repeating the five minute one.
    let second = start.addingTimeInterval(300)
    ledger.recordFailure(version: "1.2.80", now: second)
    try expectEqual(ledger.load()?.failureCount ?? 0, 2, "consecutive failures of one version accumulate")
    try expect(ledger.waitBefore(retrying: "1.2.80", now: second.addingTimeInterval(600)) != nil, "the second failure should still be waiting after ten minutes")
    try expect(ledger.waitBefore(retrying: "1.2.80", now: second.addingTimeInterval(900)) == nil, "the second failure should reopen after fifteen minutes")

    // A newly published version starts its own count rather than stacking onto the old one.
    ledger.recordFailure(version: "1.2.90", now: second)
    try expectEqual(ledger.load()?.failureCount ?? 0, 1, "a new version starts its own backoff")

    ledger.clear()
    var exhausted = start
    for _ in 0..<(UpdateLedger.backoffSeconds.count + 2) {
        ledger.recordFailure(version: "1.2.99", now: exhausted)
        exhausted = exhausted.addingTimeInterval(21_600)
    }
    let lastAttempt = exhausted.addingTimeInterval(-21_600)
    let cappedWait = ledger.waitBefore(retrying: "1.2.99", now: lastAttempt.addingTimeInterval(600))
    try expectEqual(cappedWait, 21_000, "past the last backoff step, retries cap at 6 hours instead of permanently abandoning the version")
    try expect(ledger.waitBefore(retrying: "1.2.99", now: lastAttempt.addingTimeInterval(21_600)) == nil, "after 6 hours the capped retry opens again")

    ledger.clear()
    try expect(ledger.waitBefore(retrying: "1.2.99", now: exhausted) == nil, "a successful install clears the ledger")
}

func testClientReleaseRetentionCleansOnFirstNewAppLaunch() throws {
    let tokenRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-release-retention-tests-\(UUID().uuidString)", isDirectory: true)
    let root = tokenRoot.appendingPathComponent("app", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tokenRoot) }
    let releases = root.appendingPathComponent("releases", isDirectory: true)
    try FileManager.default.createDirectory(at: releases, withIntermediateDirectories: true)
    for name in ["1.2.70", "1.2.72", "1.2.73", "1.2.74", "1.2.98", "1.2.99", "notes"] {
        try FileManager.default.createDirectory(at: releases.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    for name in [
        "failed-1.2.74-123", "staging-abcd", ".install-1.2.74.abcd",
        "replaced-1.2.0-20260822", "pre-auto-update-backup-20260821",
    ] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("staging-active"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("current").path,
        withDestinationPath: "releases/1.2.74"
    )
    let staleDate = Date().addingTimeInterval(-90_000)
    for url in [
        root.appendingPathComponent("staging-abcd"),
        root.appendingPathComponent(".install-1.2.74.abcd"),
        releases.appendingPathComponent("1.2.98"),
    ] {
        try FileManager.default.setAttributes(
            [.modificationDate: staleDate],
            ofItemAtPath: url.path
        )
    }
    try Data("legacy".utf8).write(to: tokenRoot.appendingPathComponent("usage-cache.json"))

    let result = ClientReleaseRetention.prune(appRoot: root, currentVersion: "1.2.74")
    let remaining = try FileManager.default.contentsOfDirectory(atPath: releases.path).sorted()
    try expectEqual(remaining, ["1.2.73", "1.2.74", "1.2.99", "notes"], "startup cleanup should protect a fresh newer release during the updater handoff")
    try expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("staging-active").path), "an active staging directory must not be removed")
    try expect(result.failures.isEmpty, "startup cleanup should remove test directories without failures")
    try expectEqual(result.removed.count, 9, "startup cleanup should remove stale releases, installer leftovers and legacy cache")
    try expect(!FileManager.default.fileExists(atPath: tokenRoot.appendingPathComponent("usage-cache.json").path), "legacy usage cache should be removed")
}

func testClientReleaseRetentionPreservesOnlyRecoveryCopy() throws {
    let tokenRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-release-recovery-tests-\(UUID().uuidString)", isDirectory: true)
    let root = tokenRoot.appendingPathComponent("app", isDirectory: true)
    let releases = root.appendingPathComponent("releases", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tokenRoot) }
    try FileManager.default.createDirectory(at: releases.appendingPathComponent("1.2.77"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("current").path,
        withDestinationPath: "releases/1.2.77"
    )
    for name in ["replaced-1.2.77-reinstall", "pre-auto-update-backup-first-install"] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
    }

    let result = ClientReleaseRetention.prune(appRoot: root, currentVersion: "1.2.77")
    try expect(result.failures.isEmpty, "a single-release cleanup should not fail")
    try expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("replaced-1.2.77-reinstall").path), "the only reinstall recovery copy must remain")
    try expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("pre-auto-update-backup-first-install").path), "the only legacy install backup must remain")
}

func testClientReleaseRetentionPinsActiveBridgeRollback() throws {
    let tokenRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("codex-release-bridge-retention-\(UUID().uuidString)", isDirectory: true)
    let root = tokenRoot.appendingPathComponent("app", isDirectory: true)
    let releases = root.appendingPathComponent("releases", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tokenRoot) }
    for version in ["1.2.84", "1.2.91", "1.2.97"] {
        let release = releases.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
        try version.write(to: release.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try "main".write(to: release.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
        try "updater".write(to: release.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    }
    try FileManager.default.createSymbolicLink(
        atPath: root.appendingPathComponent("current").path,
        withDestinationPath: "releases/1.2.97"
    )
    try "1.2.97\nreleases/1.2.84\n".write(
        to: root.appendingPathComponent("launch-agent-bridge.request"),
        atomically: true,
        encoding: .utf8
    )

    _ = ClientReleaseRetention.prune(appRoot: root, currentVersion: "1.2.97")
    try expect(FileManager.default.fileExists(atPath: releases.appendingPathComponent("1.2.84").path), "active bridge request must pin its real 1.2.84 rollback release")

    try FileManager.default.removeItem(at: root.appendingPathComponent("launch-agent-bridge.request"))
    _ = ClientReleaseRetention.prune(appRoot: root, currentVersion: "1.2.97")
    try expect(!FileManager.default.fileExists(atPath: releases.appendingPathComponent("1.2.84").path), "old rollback may be pruned only after the bridge request is gone")
}

func testBoundedLogRotatesBeforeExceedingLimit() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-log-\(UUID().uuidString)")
    let log = root.appendingPathComponent("test.log")
    defer { try? FileManager.default.removeItem(at: root) }

    BoundedLog.append("first\n", to: log, maximumBytes: 10)
    BoundedLog.append("second\n", to: log, maximumBytes: 10)

    try expectEqual(try String(contentsOf: log, encoding: .utf8), "second\n", "active log should contain the newest segment")
    try expectEqual(try String(contentsOf: log.appendingPathExtension("previous"), encoding: .utf8), "first\n", "one rotated segment should remain available")
}

func testBoundedLogCapsOversizedAndSerializesConcurrentWrites() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bounded-log-concurrent-\(UUID().uuidString)")
    let oversizedLog = root.appendingPathComponent("oversized.log")
    let concurrentLog = root.appendingPathComponent("concurrent.log")
    defer { try? FileManager.default.removeItem(at: root) }

    BoundedLog.append(Data(repeating: 65, count: 32), to: oversizedLog, maximumBytes: 10)
    try expectEqual((try Data(contentsOf: oversizedLog)).count, 10, "a single oversized entry must be truncated to the hard limit")

    let group = DispatchGroup()
    for index in 0..<100 {
        group.enter()
        DispatchQueue.global().async {
            BoundedLog.append("line-\(index)\n", to: concurrentLog, maximumBytes: 100_000)
            group.leave()
        }
    }
    group.wait()
    let lines = try String(contentsOf: concurrentLog, encoding: .utf8).split(separator: "\n")
    try expectEqual(lines.count, 100, "file locking must preserve every concurrent append")
    try expectEqual(Set(lines).count, 100, "concurrent appends must not overwrite one another")
}

func testClientUpdateConfigurationUsesTeamServerOrigin() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let configURL = root.appendingPathComponent("config.env")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try "WANHE_ENDPOINT=\"https://c.wanhe.cn/api/usage\"\nWANHE_INGEST_TOKEN=\"device-token\"\n".write(to: configURL, atomically: true, encoding: .utf8)
    let configuration = ClientUpdateConfiguration.load(from: configURL)
    try expectEqual(configuration?.serverURL.absoluteString, "https://c.wanhe.cn", "updater should derive the website origin from the usage endpoint")
    try expect(configuration?.manifestURL?.absoluteString.contains("/api/client/macos/update?") == true, "updater should build the manifest endpoint")
}

func testProjectActivityStoreKeepsOnlySanitizedProjectAudit() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-project-audit-\(UUID().uuidString)")
    let repository = root.appendingPathComponent("创新局")
    let subdirectory = repository.appendingPathComponent("server/private")
    let activityURL = root.appendingPathComponent("support/project-activity.json")
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: subdirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = ProjectActivityStore(activityURL: activityURL)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try store.record(workspace: subdirectory.path, taskID: "session:sensitive-session-id", now: now)
    try store.record(workspace: repository.path, taskID: "session:second-session", now: now.addingTimeInterval(60))
    let report = store.report(days: 30, now: now.addingTimeInterval(120))
    try expectEqual(report.count, 1, "project audit should merge subdirectories into their repository")
    try expectEqual(report.first?.name, "创新局", "project audit should upload only the repository name")
    try expectEqual(report.first?.sessionCount, 2, "project audit should count unique hashed sessions")
    let stored = try String(contentsOf: activityURL, encoding: .utf8)
    try expect(!stored.contains(root.path), "project audit ledger must not retain the absolute workspace path")
    try expect(!stored.contains("sensitive-session-id"), "project audit ledger must hash session identifiers")
}

func testProjectActivityBuildsReliableHumanInputOutbox() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-project-summary-\(UUID().uuidString)")
    let repository = root.appendingPathComponent("app")
    let activityURL = root.appendingPathComponent("support/project-activity.json")
    let codexHome = root.appendingPathComponent("codex")
    let sessionURL = codexHome.appendingPathComponent("sessions/2026/08/22/rollout-test.jsonl")
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: sessionURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let timestamp = formatter.string(from: now)
    let purposeTimestamp = formatter.string(from: now.addingTimeInterval(-60))
    let lines = [
        #"{"timestamp":"\#(timestamp)","type":"session_meta","payload":{"cwd":"\#(repository.path)","source":"vscode"}}"#,
        #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>自动上下文</environment_context>"}]}}"#,
        #"{"timestamp":"\#(purposeTimestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"这个项目是一个用于客户提交需求和查看进度的服务平台"}]}}"#,
        #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"请修复 /Users/example/private/project 的开工时间并检查 https://internal.example/token，password=secret-123，联系 test@example.com 或 192.168.1.10"}]}}"#,
        #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"这段 Codex 回复绝不能上传"}]}}"#,
        #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"```swift\\nimport Foundation\\nprint(1)\\n```"}]}}"#,
        #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"请检查 `print(1)` 这段内容"}]}}"#,
        #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"</image>"}]}}"#,
    ].joined(separator: "\n")
    try lines.write(to: sessionURL, atomically: true, encoding: .utf8)
    let store = ProjectActivityStore(activityURL: activityURL)
    let prepared = store.prepareSync(days: 30, now: now, codexHome: codexHome)
    try expect(prepared.inputEvents.isEmpty, "first run must not upload historical prompt text")
    try expectEqual(prepared.projects.first?.name, "app", "first run should recover sanitized recent project activity")
    let historicalRows = lines.split(separator: "\n").dropFirst().joined(separator: "\n")
    let baselineHandle = try FileHandle(forWritingTo: sessionURL)
    try baselineHandle.seekToEnd()
    try baselineHandle.write(contentsOf: Data(("\n" + historicalRows).utf8))
    try baselineHandle.close()
    let captured = store.prepareSync(days: 30, now: now.addingTimeInterval(1), codexHome: codexHome)
    let report = captured.projects.first
    let combinedInputs = captured.inputEvents.map(\.text).joined(separator: "\n")
    try expectEqual(report?.purpose, nil, "conversation heuristics must not pretend to be a project summary")
    try expectEqual(report?.summary, nil, "the last user message must not be exposed as a project summary")
    try expectEqual(captured.inputEvents.count, 3, "only genuine new human text inputs should enter the upload outbox")
    try expect(combinedInputs.contains("客户提交需求和查看进度"), "human project input should be retained")
    try expect(combinedInputs.contains("/Users/example/private/project"), "authorized input text should remain original")
    try expect(combinedInputs.contains("https://internal.example/token"), "authorized input links should remain original")
    try expect(combinedInputs.contains("test@example.com"), "authorized input text should not be summarized away")
    try expect(combinedInputs.contains("192.168.1.10"), "authorized input text should preserve the original wording")
    try expect(!combinedInputs.contains("environment_context"), "input ledger should ignore injected context")
    try expect(!combinedInputs.contains("secret-123"), "input ledger must still redact credentials")
    try expect(!combinedInputs.contains("Codex 回复"), "assistant replies must never enter input events")
    try expect(!combinedInputs.contains("import Foundation"), "code blocks must never enter input events")
    try expect(!combinedInputs.contains("print(1)"), "inline code must be removed before upload")
    let storedAfterBackfill = try String(contentsOf: activityURL, encoding: .utf8)
    try expect(!storedAfterBackfill.contains(sessionURL.path), "incremental cursor must hash conversation file paths")
    try expect(!storedAfterBackfill.contains("secret-123"), "local input outbox must not retain raw credentials")

    let appendedTimestamp = formatter.string(from: now.addingTimeInterval(60))
    let appended = #"{"timestamp":"\#(appendedTimestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"继续完善客户工单筛选和状态提醒"}]}}"#
    let handle = try FileHandle(forWritingTo: sessionURL)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(("\n" + appended + "\n").utf8))
    try handle.close()
    let incremental = store.prepareSync(days: 30, now: now.addingTimeInterval(120), codexHome: codexHome)
    try expectEqual(incremental.inputEvents.count, 4, "incremental collector should append only the newly written input")
    try expect(incremental.inputEvents.last?.text.contains("客户工单筛选") == true, "new human input should retain its exact text")
    store.acknowledgeInputEvents(ids: incremental.inputEvents.map(\.id))
    try expect(store.prepareSync(days: 30, now: now.addingTimeInterval(180), codexHome: codexHome).inputEvents.isEmpty, "acknowledged events must leave the reliable outbox")
}

func testProjectInputCursorSurvivesArchiveMoveAndPartialRows() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-move-\(UUID().uuidString)")
    let repository = root.appendingPathComponent("创新局")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions/2026/08/25")
    let archived = codexHome.appendingPathComponent("archived_sessions")
    let activityURL = root.appendingPathComponent("support/project.json")
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: archived, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let filename = "rollout-2026-08-25T13-00-00-66666666-6666-6666-6666-666666666666.jsonl"
    var file = sessions.appendingPathComponent(filename)
    try Data().write(to: file)
    let now = Date()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let store = ProjectActivityStore(activityURL: activityURL)
    _ = store.prepareSync(days: 30, now: now, codexHome: codexHome)

    func message(at date: Date, text: String) -> String {
        #"{"timestamp":"\#(formatter.string(from: date))","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(text)"}]}}"#
    }
    let meta = #"{"timestamp":"\#(formatter.string(from: now))","type":"session_meta","payload":{"id":"stable-project-session","cwd":"\#(repository.path)","source":"vscode"}}"#
    try (meta + "\n" + message(at: now.addingTimeInterval(1), text: "移动前输入") + "\n").write(
        to: file, atomically: false, encoding: .utf8
    )
    let beforeMove = store.prepareSync(days: 30, now: now.addingTimeInterval(2), codexHome: codexHome)
    try expectEqual(beforeMove.inputEvents.map(\.text), ["移动前输入"], "the live rollout should emit its first appended input once")
    store.acknowledgeInputEvents(ids: beforeMove.inputEvents.map(\.id))

    let moved = archived.appendingPathComponent(filename)
    try FileManager.default.moveItem(at: file, to: moved)
    file = moved
    let moveHandle = try FileHandle(forWritingTo: file)
    try moveHandle.seekToEnd()
    try moveHandle.write(contentsOf: Data((message(at: now.addingTimeInterval(3), text: "归档后输入") + "\n").utf8))
    try moveHandle.close()
    let afterMove = store.prepareSync(days: 30, now: now.addingTimeInterval(4), codexHome: codexHome)
    try expectEqual(afterMove.inputEvents.map(\.text), ["归档后输入"], "archive movement must reuse the stable cursor without replaying acknowledged text")
    store.acknowledgeInputEvents(ids: afterMove.inputEvents.map(\.id))

    let partialHandle = try FileHandle(forWritingTo: file)
    try partialHandle.seekToEnd()
    try partialHandle.write(contentsOf: Data(message(at: now.addingTimeInterval(5), text: "补全后的输入").utf8))
    try partialHandle.close()
    try expect(store.prepareSync(days: 30, now: now.addingTimeInterval(6), codexHome: codexHome).inputEvents.isEmpty, "an EOF partial project row must retain its cursor")
    let newlineHandle = try FileHandle(forWritingTo: file)
    try newlineHandle.seekToEnd()
    try newlineHandle.write(contentsOf: Data("\n".utf8))
    try newlineHandle.close()
    let completed = store.prepareSync(days: 30, now: now.addingTimeInterval(7), codexHome: codexHome)
    try expectEqual(completed.inputEvents.map(\.text), ["补全后的输入"], "the completed project row should be emitted after its newline arrives")
}

func testProjectOversizedRowDoesNotBlockNewerInput() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-oversized-\(UUID().uuidString)")
    let repository = root.appendingPathComponent("创新局")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions")
    let activityURL = root.appendingPathComponent("support/project.json")
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = sessions.appendingPathComponent("rollout-oversized-77777777-7777-7777-7777-777777777777.jsonl")
    try Data().write(to: file)
    let store = ProjectActivityStore(activityURL: activityURL)
    let now = Date()
    let timestamp = ISO8601DateFormatter().string(from: now)
    _ = store.prepareSync(days: 30, now: now, codexHome: codexHome)
    let meta = #"{"timestamp":"\#(timestamp)","type":"session_meta","payload":{"id":"oversized-session","cwd":"\#(repository.path)","source":"vscode"}}"#
    let event = #"{"timestamp":"\#(timestamp)","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"超大行后的项目输入"}]}}"#
    try (String(repeating: "x", count: 300_000) + "\n" + meta + "\n" + event + "\n").write(
        to: file, atomically: false, encoding: .utf8
    )
    try expect(store.prepareSync(days: 30, now: now.addingTimeInterval(1), codexHome: codexHome).inputEvents.isEmpty, "one oversized chunk may be skipped without advancing to EOF")
    let resumed = store.prepareSync(days: 30, now: now.addingTimeInterval(2), codexHome: codexHome)
    try expectEqual(resumed.inputEvents.map(\.text), ["超大行后的项目输入"], "oversized JSONL rows must not block later human input")
}

func testProjectActivityDoesNotInventPurposeForGenericProjectName() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-generic-project-\(UUID().uuidString)")
    let repository = root.appendingPathComponent("Playground")
    let activityURL = root.appendingPathComponent("support/project-activity.json")
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = ProjectActivityStore(activityURL: activityURL)
    let now = Date()
    try store.record(workspace: repository.path, taskID: "session:test", now: now)
    let purpose = store.report(days: 30, now: now).first?.purpose
    try expectEqual(purpose, nil, "generic project names must wait for a real Codex summary or administrator confirmation")
}

func testProjectActivityUsesNeutralPropertyPurpose() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-property-project-\(UUID().uuidString)")
    let repository = root.appendingPathComponent("香港房产")
    let activityURL = root.appendingPathComponent("support/project-activity.json")
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = ProjectActivityStore(activityURL: activityURL)
    let now = Date()
    try store.record(workspace: repository.path, taskID: "session:test", now: now)
    let purpose = store.report(days: 30, now: now).first?.purpose
    try expectEqual(purpose, "楼盘查询、估价与找房服务的产品研发项目", "project purpose should stay neutral for the whole team")
}

func testProjectActivityBaselineIsMetadataOnlyAndBounded() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-light-baseline-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions/2026/08/23")
    let activityURL = root.appendingPathComponent("support/project-activity.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let historical = #"{"timestamp":"2026-08-23T12:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"历史文字不应补采"}]}}"#
    for index in 0..<600 {
        try historical.write(
            to: sessions.appendingPathComponent("rollout-\(index).jsonl"),
            atomically: true,
            encoding: .utf8
        )
    }
    let store = ProjectActivityStore(activityURL: activityURL)
    let startedAt = Date()
    let report = store.prepareSync(days: 30, now: Date(), codexHome: codexHome)
    let elapsed = Date().timeIntervalSince(startedAt)
    try expect(report.inputEvents.isEmpty, "metadata baseline must never upload historical prompts")
    try expect(elapsed < 1.0, "600-file metadata baseline should stay below one second")
    let stored = try String(contentsOf: activityURL, encoding: .utf8)
    try expect(stored.contains("\"inputEventCollectionVersion\" : 3"), "metadata backfill should persist the v3 cursor format")
    try expect(!stored.contains("历史文字不应补采"), "metadata backfill must not retain prompt text in its ledger")
}

func testProjectActivityBackfillsHistoryForPreBackfillInstalls() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-legacy-backfill-\(UUID().uuidString)")
    let codexHome = root.appendingPathComponent("codex")
    let sessions = codexHome.appendingPathComponent("sessions/2026/09/01")
    let repository = root.appendingPathComponent("LegacyProject")
    let activityURL = root.appendingPathComponent("support/project-activity.json")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repository.appendingPathComponent(".git"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: activityURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date()
    let timestamp = ISO8601DateFormatter().string(from: now)
    let file = sessions.appendingPathComponent("rollout-legacy.jsonl")
    let meta = #"{"type":"session_meta","payload":{"id":"legacy-session","cwd":""# + repository.path + #""}}"#
    let event = #"{"timestamp":""# + timestamp + #"","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"历史项目输入"}]}}"#
    try (meta + "\n" + event + "\n").write(to: file, atomically: true, encoding: .utf8)
    let fileSize = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! UInt64

    // Simulate a pre-backfill (1.2.85-era) ledger: input events already baselined at v3
    // with a cursor at EOF, project history empty, and no backfill marker.
    let cursorKey = SHA256.hash(data: Data("rollout-legacy.jsonl".utf8)).map { String(format: "%02x", $0) }.joined()
    let ledger: [String: Any] = [
        "projects": [:],
        "conversationCursors": [cursorKey: ["offset": fileSize, "isSubagent": false, "updatedAt": now.timeIntervalSince1970] as [String: Any]],
        "inputEventCollectionVersion": 3,
    ]
    try JSONSerialization.data(withJSONObject: ledger).write(to: activityURL)

    let store = ProjectActivityStore(activityURL: activityURL)
    let report = store.prepareSync(days: 30, now: now, codexHome: codexHome)
    try expectEqual(report.projects.first?.name, "LegacyProject", "legacy installs must recover project history once")
    try expect(report.inputEvents.isEmpty, "baselined devices must not re-upload historical prompts")
    let stored = try String(contentsOf: activityURL, encoding: .utf8)
    try expect(stored.contains("activityBackfillVersion"), "the one-time backfill must be marked so it never repeats")
    try expect(!stored.contains("历史项目输入"), "the recovery backfill must stay metadata-only")

    let again = store.prepareSync(days: 30, now: now.addingTimeInterval(60), codexHome: codexHome)
    try expectEqual(again.projects.first?.sessionCount, 1, "the recovery backfill must not duplicate sessions on later syncs")
}

func testDesktopMonitorInstallerMigratesPackagedMonitor() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-monitor-installer-\(UUID().uuidString)")
    let release = root.appendingPathComponent("release")
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try "#!/bin/zsh\necho audit\n".write(
        to: release.appendingPathComponent("codex-light-codex-monitor"), atomically: true, encoding: .utf8
    )
    try "<string>__MONITOR_PATH__</string><string>__HOME__</string>".write(
        to: release.appendingPathComponent("com.codex.traffic-light-codex-monitor.plist.template"), atomically: true, encoding: .utf8
    )

    let installed = try DesktopMonitorInstaller.install(from: release, home: home, restartService: false)
    try expect(installed, "packaged desktop monitor should install on first launch")
    let monitor = home.appendingPathComponent(".codex/bin/codex-light-codex-monitor")
    let plist = home.appendingPathComponent("Library/LaunchAgents/com.codex.traffic-light-codex-monitor.plist")
    try expectEqual(try String(contentsOf: monitor, encoding: .utf8), "#!/bin/zsh\necho audit\n", "installer should copy the packaged monitor")
    let rendered = try String(contentsOf: plist, encoding: .utf8)
    try expect(rendered.contains(monitor.path), "installer should render the exact monitor path")
    try expect(rendered.contains(home.path), "installer should render the exact home path")
    let unchanged = try DesktopMonitorInstaller.install(from: release, home: home, restartService: false)
    try expect(!unchanged, "unchanged monitor installation should not restart or rewrite")
}

func testDesktopMonitorArchivesStaleBridgeAndPreparesCurrentRelease() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("monitor-stale-bridge-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let helper = appRoot.appendingPathComponent("releases/1.2.117/wanhe-status-updater")
    let request = appRoot.appendingPathComponent("launch-agent-bridge.request")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "1.2.117\n".write(to: helper.deletingLastPathComponent().appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: appRoot.appendingPathComponent("current"), withDestinationURL: helper.deletingLastPathComponent())
    try "1.2.93\nreleases/1.2.84\n".write(to: request, atomically: true, encoding: .utf8)
    let helperScript = """
    #!/bin/zsh
    set -eu
    app_root="$HOME/.wanhe-codex-token/app"
    if [[ "$1" == "--prepare-legacy-launch-agent-bridge" ]]; then
      [[ -d "$app_root/launch-agent-bridge.lock" ]] || exit 65
      : > "$HOME/prepare-held-lock"
      printf '1.2.117\\nreleases/1.2.84\\n' > "$app_root/launch-agent-bridge.request"
      exit 0
    fi
    if [[ "$1" == "--bridge-launch-agents" ]]; then
      printf '%s|%s\\n' "$2" "$3" > "$HOME/bridge-invocation"
      : > "$app_root/launch-agent-bridge-1.2.117.done"
      exit 0
    fi
    exit 64
    """
    try helperScript.write(to: helper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

    let monitor = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("scripts/codex-light-codex-monitor")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = [monitor.path]
    process.environment = [
        "HOME": home.path,
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "CODEX_LIGHT_MONITOR_ONCE": "1",
        "CODEX_LIGHT_LOG_DB": root.appendingPathComponent("missing-log.sqlite").path,
        "CODEX_LIGHT_STATE_DB": root.appendingPathComponent("missing-state.sqlite").path,
    ]
    try process.run()
    process.waitUntilExit()
    try expectEqual(process.terminationStatus, 0, "monitor stale-request recovery fixture must finish")
    try expectEqual(
        try String(contentsOf: appRoot.appendingPathComponent("launch-agent-bridge-stale.failed"), encoding: .utf8),
        "1.2.93\nreleases/1.2.84\n",
        "monitor must archive a request owned by the prior embedded release"
    )
    try expectEqual(try String(contentsOf: home.appendingPathComponent("bridge-invocation"), encoding: .utf8), "1.2.117|releases/1.2.84\n", "same monitor pass must prepare and invoke the current signed helper")
    try expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("prepare-held-lock").path), "monitor must hold the bridge lock before request preparation")
    try expect(!FileManager.default.fileExists(atPath: request.path), "successful current bridge must consume its request")
    try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge.lock").path), "bridge lock must be removed after the helper exits")
}

func testMainAppLaunchAgentForceRebootstrapsUnchangedSignedTarget() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("main-launch-agent-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let release = home.appendingPathComponent(".wanhe-codex-token/app/current")
    try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let template = """
    <?xml version="1.0"?><plist><dict>
    <key>Label</key><string>com.codex.traffic-light-mxp</string>
    <key>ProgramArguments</key><array><string>__APP_PATH__</string></array>
    <key>EnvironmentVariables</key><dict><key>HOME</key><string>__HOME__</string></dict>
    </dict></plist>
    """
    try template.write(
        to: release.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"),
        atomically: true,
        encoding: .utf8
    )
    var commands: [[String]] = []
    var bootoutSeen = false
    let runner: ([String]) -> MainAppLaunchctlResult = { arguments in
        commands.append(arguments)
        if arguments.first == "bootout" { bootoutSeen = true }
        if arguments.first == "print", bootoutSeen {
            return MainAppLaunchctlResult(status: 3, output: "Could not find service")
        }
        return MainAppLaunchctlResult(
            status: arguments.first == "bootout" ? 3 : 0,
            output: arguments.first == "bootout" ? "Could not find service" : ""
        )
    }

    let installed = try MainAppLaunchAgentInstaller.install(
        from: release,
        home: home,
        userID: 501,
        forceRebootstrap: true,
        runLaunchctl: runner
    )
    try expect(installed, "a new signed target must force a fresh launchd registration")
    let service = "gui/501/com.codex.traffic-light-mxp"
    try expectEqual(commands, [
        ["print", service],
        ["bootout", service],
        ["print", service],
        ["bootstrap", "gui/501", home.appendingPathComponent("Library/LaunchAgents/com.codex.traffic-light-mxp.plist").path],
    ], "forced activation must bootout and bootstrap even when bootout reports an absent job")
    let rendered = try String(
        contentsOf: home.appendingPathComponent("Library/LaunchAgents/com.codex.traffic-light-mxp.plist"),
        encoding: .utf8
    )
    try expect(rendered.contains(home.appendingPathComponent(".wanhe-codex-token/app/current/CodexTrafficLightApp").path), "launch agent must retain the stable current path")

    commands.removeAll()
    bootoutSeen = false
    let repeated = try MainAppLaunchAgentInstaller.install(
        from: release,
        home: home,
        userID: 501,
        forceRebootstrap: true,
        runLaunchctl: runner
    )
    try expect(repeated, "an unchanged plist still needs a rebootstrap after a cdhash change")
    try expectEqual(commands.map(\.first), ["print", "bootout", "print", "bootstrap"], "repeated signed activation must prove removal before refreshing registration")
}

func testMainAppLaunchAgentRepairsMissingJobAndSurfacesBootstrapFailure() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("missing-main-launch-agent-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let release = home.appendingPathComponent(".wanhe-codex-token/app/current")
    try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try "__APP_PATH__\n__HOME__\n".write(
        to: release.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"),
        atomically: true,
        encoding: .utf8
    )
    var commands: [[String]] = []
    let repaired = try MainAppLaunchAgentInstaller.install(
        from: release,
        home: home,
        userID: 502,
        runLaunchctl: { arguments in
            commands.append(arguments)
            if arguments.first == "print" { return MainAppLaunchctlResult(status: 113, output: "Could not find service") }
            return MainAppLaunchctlResult(status: 0)
        }
    )
    try expect(repaired, "a missing registered job should be restored")
    try expectEqual(commands.map(\.first), ["print", "bootout", "print", "bootstrap"], "missing-job repair must prove absence before registration")

    var bootoutCompleted = false
    do {
        _ = try MainAppLaunchAgentInstaller.install(
            from: release,
            home: home,
            userID: 502,
            forceRebootstrap: true,
            runLaunchctl: { arguments in
                if arguments.first == "bootout" { bootoutCompleted = true }
                if arguments.first == "print", bootoutCompleted {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments.first == "bootstrap" {
                    return MainAppLaunchctlResult(status: 9, output: "simulated non-EIO bootstrap rejection")
                }
                return MainAppLaunchctlResult(status: 0)
            }
        )
        throw TestFailure(description: "bootstrap failure should abort activation and trigger updater rollback")
    } catch let error as MainAppLaunchAgentError {
        try expect(error.description.contains("bootstrap"), "bootstrap failures should remain diagnosable")
    }

    var reachedBootstrap = false
    do {
        _ = try MainAppLaunchAgentInstaller.install(
            from: release,
            home: home,
            userID: 502,
            forceRebootstrap: true,
            runLaunchctl: { arguments in
                if arguments.first == "bootout" {
                    return MainAppLaunchctlResult(status: 5, output: "operation not permitted")
                }
                if arguments.first == "bootstrap" { reachedBootstrap = true }
                return MainAppLaunchctlResult(status: 0)
            }
        )
        throw TestFailure(description: "non-absence bootout errors must stop activation")
    } catch let error as MainAppLaunchAgentError {
        try expect(error.description.contains("bootout"), "non-absence bootout failure should remain diagnosable")
        try expect(!reachedBootstrap, "bootstrap must not run after a real bootout failure")
    }
}

func testLaunchAgentInstallersRetryEIOOnlyAfterConfirmedAbsence() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-eio-retry-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let release = home.appendingPathComponent(".wanhe-codex-token/app/current")
    try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try "__APP_PATH__\n__HOME__\n".write(
        to: release.appendingPathComponent("\(MainAppLaunchAgentInstaller.label).plist.template"),
        atomically: true,
        encoding: .utf8
    )
    try "__UPDATER_PATH__\n__HOME__\n".write(
        to: release.appendingPathComponent("\(UpdaterLaunchAgentInstaller.label).plist.template"),
        atomically: true,
        encoding: .utf8
    )

    do {
        let service = "gui/516/\(MainAppLaunchAgentInstaller.label)"
        var bootouts = 0
        var bootstraps = 0
        var pauses = 0
        var absenceChecks = 0
        let installed = try MainAppLaunchAgentInstaller.install(
            from: release,
            home: home,
            userID: 516,
            forceRebootstrap: true,
            bootstrapRetryPause: { pauses += 1 },
            runLaunchctl: { arguments in
                if arguments == ["print", service] {
                    if bootouts == 0 { return MainAppLaunchctlResult(status: 0, output: "state = running") }
                    absenceChecks += 1
                    if bootstraps == 0, absenceChecks <= 2 {
                        return MainAppLaunchctlResult(status: 0, output: "state = waiting")
                    }
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments == ["bootout", service] {
                    bootouts += 1
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "bootstrap" {
                    bootstraps += 1
                    return bootstraps == 1
                        ? MainAppLaunchctlResult(status: 5, output: "Bootstrap failed: 5: Input/output error")
                        : MainAppLaunchctlResult(status: 0)
                }
                return MainAppLaunchctlResult(status: 0)
            }
        )
        try expect(installed, "main installer should recover from one transient EIO")
        try expectEqual(bootstraps, 2, "main bootstrap should retry exactly once after EIO")
        try expectEqual(bootouts, 2, "EIO retry must start with a fresh bootout")
        try expectEqual(absenceChecks, 5, "bootstrap must wait through registered states, then re-prove absence around EIO retry")
        try expectEqual(pauses, 3, "two removal polls and one EIO backoff must remain bounded")
    }

    do {
        let service = "gui/517/\(UpdaterLaunchAgentInstaller.label)"
        var bootouts = 0
        var bootstraps = 0
        var absenceChecks = 0
        let installed = try UpdaterLaunchAgentInstaller.install(
            from: release,
            home: home,
            userID: 517,
            forceRebootstrap: true,
            bootstrapRetryPause: {},
            runLaunchctl: { arguments in
                if arguments == ["print", service] {
                    if bootouts == 0 { return MainAppLaunchctlResult(status: 0, output: "state = exited") }
                    absenceChecks += 1
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments == ["bootout", service] {
                    bootouts += 1
                    return MainAppLaunchctlResult(status: 5, output: "Boot-out failed: 5: Input/output error")
                }
                if arguments.first == "bootstrap" {
                    bootstraps += 1
                    return bootstraps == 1
                        ? MainAppLaunchctlResult(status: 5, output: "Bootstrap failed: 5: Input/output error")
                        : MainAppLaunchctlResult(status: 0)
                }
                return MainAppLaunchctlResult(status: 0)
            }
        )
        try expect(installed, "updater installer may continue after bootout EIO only when launchd proves the job absent")
        try expectEqual(bootstraps, 2, "updater bootstrap should also retry exactly once after EIO")
        try expectEqual(bootouts, 2, "updater EIO retry must perform a fresh bootout")
        try expectEqual(absenceChecks, 4, "bootout and bootstrap EIO paths must each prove absence around backoff")
    }

    do {
        let service = "gui/518/\(MainAppLaunchAgentInstaller.label)"
        var bootouts = 0
        var bootstraps = 0
        do {
            _ = try MainAppLaunchAgentInstaller.install(
                from: release,
                home: home,
                userID: 518,
                forceRebootstrap: true,
                bootstrapRetryPause: {},
                runLaunchctl: { arguments in
                    if arguments == ["print", service] {
                        return MainAppLaunchctlResult(status: 0, output: "state = running")
                    }
                    if arguments == ["bootout", service] {
                        bootouts += 1
                        return MainAppLaunchctlResult(status: 0)
                    }
                    if arguments.first == "bootstrap" {
                        bootstraps += 1
                        return MainAppLaunchctlResult(status: 5, output: "Bootstrap failed: 5: Input/output error")
                    }
                    return MainAppLaunchctlResult(status: 0)
                }
            )
            throw TestFailure(description: "a still-registered service must prohibit EIO bootstrap retry")
        } catch let error as MainAppLaunchAgentError {
            try expect(error.description.contains("bootout"), "persistent registration must be reported as removal failure")
        }
        try expectEqual(bootouts, 1, "initial accepted bootout must be followed by explicit absence verification")
        try expectEqual(bootstraps, 0, "service still registered must prevent even the first bootstrap")
    }
}

func testLaunchAgentBridgeWaitsForOldUpdaterAndRefreshesBothJobs() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let previous = appRoot.appendingPathComponent("releases/1.2.90")
    let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
    let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createSymbolicLink(atPath: appRoot.appendingPathComponent("current").path, withDestinationPath: "releases/\(ClientVersion.current)")
    try "\(ClientVersion.current)\n".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "1.2.90\n".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "__APP_PATH__\n__HOME__\n".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
    try "__UPDATER_PATH__\n__HOME__\n".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
    try "old main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
    try "old updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)

    var commands: [[String]] = []
    var updaterPolls = 0
    var pauses = 0
    var takeoverTargets: [String] = []
    var absentServices: Set<String> = []
    let result = try LaunchAgentUpdateBridge.run(
        targetVersion: "\(ClientVersion.current)",
        previousTarget: "releases/1.2.90",
        home: home,
        userID: 503,
        maximumUpdaterPolls: 4,
        pause: { pauses += 1 },
        runLaunchctl: { arguments in
            commands.append(arguments)
            if arguments.first == "bootout", arguments.count == 2 {
                absentServices.insert(arguments[1])
                return MainAppLaunchctlResult(status: 0)
            }
            if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                return MainAppLaunchctlResult(status: 3, output: "Could not find service")
            }
            if arguments.first == "bootstrap" {
                if arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                    absentServices.remove("gui/503/\(MainAppLaunchAgentInstaller.label)")
                }
                if arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                    absentServices.remove("gui/503/\(UpdaterLaunchAgentInstaller.label)")
                }
            }
            if arguments == ["print", "gui/503/com.codex.traffic-light-mxp"] {
                return MainAppLaunchctlResult(status: 0, output: "state = running")
            }
            if arguments == ["print", "gui/503/com.codex.traffic-light-mxp-updater"] {
                updaterPolls += 1
                return MainAppLaunchctlResult(status: 0, output: updaterPolls <= 2 ? "state = running" : "state = exited\nlast exit code = 0")
            }
            return MainAppLaunchctlResult(status: 0)
        },
        takeOverLegacyUpdater: { previousTarget in
            try expect(commands.isEmpty, "legacy updater takeover must finish before launchd registration changes")
            takeoverTargets.append(previousTarget)
        }
    )
    try expectEqual(result, .completed, "bridge should complete after the old updater exits")
    try expectEqual(pauses, 2, "bridge must wait instead of booting out a running predecessor updater")
    try expectEqual(takeoverTargets, ["releases/1.2.90"], "legacy bridge must take ownership from the exact predecessor")
    let mainBootout = commands.firstIndex(of: ["bootout", "gui/503/com.codex.traffic-light-mxp"])
    let updaterBootout = commands.firstIndex(of: ["bootout", "gui/503/com.codex.traffic-light-mxp-updater"])
    try expect(mainBootout != nil && updaterBootout != nil && mainBootout! < updaterBootout!, "main must be repaired before the updater registration")
    try expect(FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "successful bridge should persist an idempotency marker")

    commands.removeAll()
    let repeated = try LaunchAgentUpdateBridge.run(
        targetVersion: "\(ClientVersion.current)",
        previousTarget: "releases/1.2.90",
        home: home,
        userID: 503,
        runLaunchctl: { arguments in commands.append(arguments); return MainAppLaunchctlResult(status: 0) }
    )
    try expectEqual(repeated, .alreadyCompleted, "completed bridge should be idempotent")
    try expect(commands.isEmpty, "completed bridge must not touch launchd again")
}

func testLaunchAgentBridgeRecoversBeforeSwapAndAfterLegacyRollback() throws {
    let scenarios: [(predecessorMovesFirst: Bool, mainBootstrapFails: Bool)] = [
        (false, false), (true, false), (false, true),
    ]
    for scenario in scenarios {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-recover-\(scenario.predecessorMovesFirst)-\(scenario.mainBootstrapFails)-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
        let previous = appRoot.appendingPathComponent("releases/1.2.84")
        let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let current = appRoot.appendingPathComponent("current")
        try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/1.2.84")
        try "1.2.84".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
        try "old updater".write(to: previous.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
        try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
        try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
        try "__APP_PATH__\n__HOME__\n".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
        try "__UPDATER_PATH__\n__HOME__\n".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
        try "stable main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
        try "stable updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)

        var updaterBootstrapped = false
        var mainBootstrapAttempts = 0
        var absentServices: Set<String> = []
        do {
            let result = try LaunchAgentUpdateBridge.run(
                targetVersion: "\(ClientVersion.current)",
                previousTarget: "releases/1.2.84",
                home: home,
                userID: 511,
                maximumUpdaterPolls: 0,
                allowActivationFromPrevious: true,
                pause: {},
                runLaunchctl: { arguments in
                    if arguments.first == "bootout", arguments.count == 2 {
                        absentServices.insert(arguments[1])
                        return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                    }
                    if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                        return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                    }
                    if arguments.first == "bootstrap" {
                        if arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                            absentServices.remove("gui/511/\(MainAppLaunchAgentInstaller.label)")
                        }
                        if arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                            absentServices.remove("gui/511/\(UpdaterLaunchAgentInstaller.label)")
                        }
                    }
                    if arguments == ["print", "gui/511/com.codex.traffic-light-mxp"] {
                        return MainAppLaunchctlResult(status: 0, output: "state = running")
                    }
                    if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp.plist") == true {
                        mainBootstrapAttempts += 1
                        if scenario.mainBootstrapFails && mainBootstrapAttempts == 1 {
                            return MainAppLaunchctlResult(status: 9, output: "simulated non-EIO target rejection")
                        }
                    }
                    if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp-updater.plist") == true {
                        updaterBootstrapped = true
                        return MainAppLaunchctlResult(status: 0)
                    }
                    if arguments == ["print", "gui/511/com.codex.traffic-light-mxp-updater"] {
                        return updaterBootstrapped
                            ? MainAppLaunchctlResult(status: 0, output: "state = exited\nlast exit code = 0")
                            : MainAppLaunchctlResult(status: 3, output: "Could not find service")
                    }
                    return MainAppLaunchctlResult(status: 0)
                },
                takeOverLegacyUpdater: { _ in
                    if scenario.predecessorMovesFirst {
                        try FileManager.default.removeItem(at: current)
                        try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
                    }
                }
            )
            try expect(!scenario.mainBootstrapFails, "failed recovery activation must not report success")
            try expectEqual(result, .completed, "target helper must recover whether it sees the pre-swap release or the predecessor's concurrent swap")
            try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/\(ClientVersion.current)", "legacy recovery must finish on the signed target")
            try expect(FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "legacy recovery must write done only after both jobs pass")
        } catch let error as LaunchAgentUpdateBridgeError {
            try expect(scenario.mainBootstrapFails, "only the injected activation failure should enter rollback: \(error)")
            try expect(error.description.contains("activation failed"), "recovery activation failure must remain diagnosable")
            try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.84", "failed recovery must restore the verified predecessor")
            try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "failed recovery must not write done")
            }
    }
}

func testLaunchAgentBridgeRollsBackAndRejectsLateUnsafeCapture() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-rollback-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let previous = appRoot.appendingPathComponent("releases/1.2.90")
    let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
    let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let current = appRoot.appendingPathComponent("current")
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "1.2.90".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "old updater".write(to: previous.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "__APP_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
    try "__UPDATER_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
    try "stable main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
    try "stable updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)
    var mainBootstrapCount = 0
    var absentServices: Set<String> = []
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.90",
            home: home,
            userID: 504,
            runLaunchctl: { arguments in
                if arguments.first == "bootout", arguments.count == 2 {
                    absentServices.insert(arguments[1])
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp.plist") == true {
                    absentServices.remove("gui/504/\(MainAppLaunchAgentInstaller.label)")
                    mainBootstrapCount += 1
                    if mainBootstrapCount == 1 { return MainAppLaunchctlResult(status: 9, output: "simulated non-EIO rejection") }
                }
                if arguments.first == "bootstrap", arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                    absentServices.remove("gui/504/\(UpdaterLaunchAgentInstaller.label)")
                }
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in }
        )
        throw TestFailure(description: "failed new registration should not be reported as successful")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("activation failed"), "bridge should report activation failure after successful rollback")
    }
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.90", "bridge failure must atomically restore the previous release")
    try expectEqual(mainBootstrapCount, 2, "rollback must bootstrap the old main registration after the new one fails")
    let failedAttempt = UpdateLedger(url: home.appendingPathComponent(".wanhe-codex-token/update-attempts.json")).load()
    try expectEqual(failedAttempt?.version, "\(ClientVersion.current)", "bridge must persist target backoff before the rollback updater starts")

    try FileManager.default.removeItem(at: current)
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    var targetMainEIOBootstraps = 0
    var targetMainBootouts = 0
    var successfulRollbackBootstraps = 0
    var rollbackAbsentServices: Set<String> = []
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.90",
            home: home,
            userID: 504,
            runLaunchctl: { arguments in
                let currentTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path)
                let mainService = "gui/504/\(MainAppLaunchAgentInstaller.label)"
                if currentTarget == "releases/1.2.90", arguments.first == "bootout", arguments.count == 2 {
                    rollbackAbsentServices.insert(arguments[1])
                    return MainAppLaunchctlResult(status: 0)
                }
                if currentTarget == "releases/1.2.90", arguments.first == "print", arguments.count == 2,
                   rollbackAbsentServices.contains(arguments[1]) {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments == ["print", mainService] {
                    if currentTarget == "releases/\(ClientVersion.current)", targetMainBootouts >= 1 {
                        return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                    }
                    return MainAppLaunchctlResult(status: 0, output: "state = running")
                }
                if arguments == ["bootout", mainService], currentTarget == "releases/\(ClientVersion.current)" {
                    targetMainBootouts += 1
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "bootstrap" {
                    if currentTarget == "releases/\(ClientVersion.current)",
                       arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                        targetMainEIOBootstraps += 1
                        return MainAppLaunchctlResult(status: 5, output: "Bootstrap failed: 5: Input/output error")
                    }
                    if currentTarget == "releases/1.2.90" {
                        if arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                            rollbackAbsentServices.remove("gui/504/\(MainAppLaunchAgentInstaller.label)")
                        }
                        if arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                            rollbackAbsentServices.remove("gui/504/\(UpdaterLaunchAgentInstaller.label)")
                        }
                        successfulRollbackBootstraps += 1
                    }
                }
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in }
        )
        throw TestFailure(description: "persistent target EIO must roll back")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("activation failed"), "persistent target EIO must preserve the activation failure")
    }
    try expectEqual(targetMainEIOBootstraps, 2, "target main should receive only one controlled EIO retry")
    try expectEqual(successfulRollbackBootstraps, 2, "persistent target EIO must restore both previous launch agents")
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.90", "persistent target EIO must restore previous current")

    try FileManager.default.removeItem(at: current)
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    var updaterBootstrapCount = 0
    var rollbackMainBootstraps = 0
    absentServices.removeAll()
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.90",
            home: home,
            userID: 504,
            maximumUpdaterPolls: 0,
            runLaunchctl: { arguments in
                if arguments.first == "bootout", arguments.count == 2 {
                    absentServices.insert(arguments[1])
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments == ["print", "gui/504/com.codex.traffic-light-mxp"] {
                    return MainAppLaunchctlResult(status: 0, output: "state = running")
                }
                if arguments == ["print", "gui/504/com.codex.traffic-light-mxp-updater"] {
                    return MainAppLaunchctlResult(status: 0, output: "state = exited")
                }
                if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp-updater.plist") == true {
                    absentServices.remove("gui/504/\(UpdaterLaunchAgentInstaller.label)")
                    updaterBootstrapCount += 1
                    if updaterBootstrapCount == 1 { return MainAppLaunchctlResult(status: 9, output: "simulated non-EIO updater rejection") }
                }
                if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp.plist") == true {
                    absentServices.remove("gui/504/\(MainAppLaunchAgentInstaller.label)")
                    rollbackMainBootstraps += 1
                }
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in }
        )
        throw TestFailure(description: "updater bootstrap failure must roll the whole release back")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("activation failed"), "updater activation failure should report a completed rollback")
    }
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.90", "updater bootstrap failure must restore the old current target")
    try expectEqual(updaterBootstrapCount, 2, "rollback must rebootstrap the old updater after the new updater bootstrap fails")
    try expectEqual(rollbackMainBootstraps, 2, "main activation and rollback must each bootstrap once")
    try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "failed bridge must never write a completion marker")

    try FileManager.default.removeItem(at: current)
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    var rollbackUpdaterEIOs = 0
    var rollbackMainWasAttempted = false
    absentServices.removeAll()
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.90",
            home: home,
            userID: 504,
            runLaunchctl: { arguments in
                let currentTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: current.path)
                if arguments.first == "bootout", arguments.count == 2 {
                    absentServices.insert(arguments[1])
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments == ["print", "gui/504/\(MainAppLaunchAgentInstaller.label)"] {
                    return MainAppLaunchctlResult(status: 0, output: "state = running")
                }
                if arguments == ["print", "gui/504/\(UpdaterLaunchAgentInstaller.label)"] {
                    return currentTarget == "releases/1.2.90"
                        ? MainAppLaunchctlResult(status: 3, output: "Could not find service")
                        : MainAppLaunchctlResult(status: 0, output: "state = exited")
                }
                if arguments.first == "bootstrap",
                   arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true,
                   currentTarget == "releases/1.2.90" {
                    absentServices.remove("gui/504/\(UpdaterLaunchAgentInstaller.label)")
                    rollbackUpdaterEIOs += 1
                    return MainAppLaunchctlResult(status: 5, output: "Bootstrap failed: 5: Input/output error")
                }
                if arguments.first == "bootstrap",
                   arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                    if currentTarget == "releases/1.2.90" {
                        absentServices.remove("gui/504/\(MainAppLaunchAgentInstaller.label)")
                        rollbackMainWasAttempted = true
                        return MainAppLaunchctlResult(status: 0)
                    }
                    return MainAppLaunchctlResult(status: 9, output: "simulated target main failure")
                }
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in }
        )
        throw TestFailure(description: "persistent rollback updater EIO must remain a rollback failure")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("rollback failed"), "persistent rollback EIO must remain visible")
    }
    try expectEqual(rollbackUpdaterEIOs, 2, "rollback updater should receive only one controlled EIO retry")
    try expect(rollbackMainWasAttempted, "rollback main restoration must run even when updater retry is exhausted")
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.90", "rollback EIO must retain the verified previous current target")

    var touchedLaunchd = false
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/\(ClientVersion.current)",
            home: home,
            userID: 504,
            runLaunchctl: { _ in touchedLaunchd = true; return MainAppLaunchctlResult(status: 0) }
        )
        throw TestFailure(description: "late capture of the new target must be rejected")
    } catch LaunchAgentUpdateBridgeError.unsafePreviousTarget {
        try expect(!touchedLaunchd, "unsafe late capture must not mutate launchd state")
    }
}

func testLaunchAgentBridgeRefusesMissingRollbackRelease() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-missing-rollback-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let previous = appRoot.appendingPathComponent("releases/1.2.84")
    let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
    let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let current = appRoot.appendingPathComponent("current")
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "1.2.84".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "old updater".write(to: previous.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "__APP_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
    try "__UPDATER_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
    try "stable main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
    try "stable updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)

    var mainBootstrapCount = 0
    var mainWasBootedOut = false
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.84",
            home: home,
            userID: 505,
            runLaunchctl: { arguments in
                if arguments == ["bootout", "gui/505/\(MainAppLaunchAgentInstaller.label)"] {
                    mainWasBootedOut = true
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments == ["print", "gui/505/\(MainAppLaunchAgentInstaller.label)"], mainWasBootedOut {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp.plist") == true {
                    mainBootstrapCount += 1
                    if mainBootstrapCount == 1 {
                        // Model the real race where startup retention removed
                        // the legacy updater's rollback release.
                        try? FileManager.default.removeItem(at: previous)
                        return MainAppLaunchctlResult(status: 9, output: "simulated non-EIO target rejection")
                    }
                }
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in }
        )
        throw TestFailure(description: "a vanished rollback release must not produce a dead current link")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("rollback failed"), "missing rollback release must be surfaced as a terminal rollback failure")
    }
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/\(ClientVersion.current)", "bridge must leave current on the existing target instead of swapping to a missing release")
    try expectEqual(mainBootstrapCount, 1, "bridge must revalidate rollback contents before any rollback launchd mutation")
    try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "failed rollback must never write a completion marker")
}

func testLaunchAgentBridgeRejectsNonOlderPreviousBeforeLaunchd() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("launch-agent-bridge-version-order-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    for previous in ["releases/\(ClientVersion.current)", "releases/\(ClientVersion.current).1", "releases/1.2.bad", "releases/1.2.999999999999999999999"] {
        var touchedLaunchd = false
        do {
            _ = try LaunchAgentUpdateBridge.run(
                targetVersion: "\(ClientVersion.current)",
                previousTarget: previous,
                home: root,
                runLaunchctl: { _ in
                    touchedLaunchd = true
                    return MainAppLaunchctlResult(status: 0)
                }
            )
            throw TestFailure(description: "non-older previous version should be rejected: \(previous)")
        } catch LaunchAgentUpdateBridgeError.unsafePreviousTarget {
            try expect(!touchedLaunchd, "invalid version ordering must be rejected before launchd: \(previous)")
        }
    }
}

func testLaunchAgentBridgePreemptsSelfBridgingUpdater() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-self-bridging-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let previous = appRoot.appendingPathComponent("releases/1.2.93")
    let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
    let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let current = appRoot.appendingPathComponent("current")
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/1.2.93")
    try "1.2.93".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "old updater".write(to: previous.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "__APP_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
    try "__UPDATER_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
    try "stable main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
    try "stable updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)

    var takeoverCalled = false
    var newUpdaterWasBootstrapped = false
    var newUpdaterPolls = 0
    var commands: [[String]] = []
    var absentServices: Set<String> = []
    let result = try LaunchAgentUpdateBridge.run(
        targetVersion: "\(ClientVersion.current)",
        previousTarget: "releases/1.2.93",
        home: home,
        userID: 506,
        maximumUpdaterPolls: 0,
        allowActivationFromPrevious: true,
        pause: {},
        runLaunchctl: { arguments in
            commands.append(arguments)
            if arguments.first == "bootout", arguments.count == 2 {
                absentServices.insert(arguments[1])
                return MainAppLaunchctlResult(status: 0)
            }
            if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                return MainAppLaunchctlResult(status: 3, output: "Could not find service")
            }
            if arguments.first == "bootstrap" {
                if arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                    absentServices.remove("gui/506/\(MainAppLaunchAgentInstaller.label)")
                }
                if arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                    absentServices.remove("gui/506/\(UpdaterLaunchAgentInstaller.label)")
                }
            }
            if arguments == ["print", "gui/506/com.codex.traffic-light-mxp"] {
                return MainAppLaunchctlResult(status: 0, output: "state = running")
            }
            if arguments == ["print", "gui/506/com.codex.traffic-light-mxp-updater"] {
                if !newUpdaterWasBootstrapped {
                    return MainAppLaunchctlResult(status: 0, output: "state = exited\nlast exit code = 0")
                }
                newUpdaterPolls += 1
                return MainAppLaunchctlResult(
                    status: 0,
                    output: newUpdaterPolls <= 20 ? "state = running" : "state = exited\nlast exit code = 0"
                )
            }
            if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp-updater.plist") == true {
                newUpdaterWasBootstrapped = true
            }
            return MainAppLaunchctlResult(status: 0)
        },
        takeOverLegacyUpdater: { previousTarget in
            try expectEqual(previousTarget, "releases/1.2.93", "pre-swap takeover must stay bound to the actual current predecessor")
            // Model the hardest interleaving: the predecessor already changed
            // current and completed one main registration before its whole
            // process group was retired. The target must converge by doing one
            // final force rebootstrap after exclusive takeover.
            try FileManager.default.removeItem(at: current)
            try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
            takeoverCalled = true
        }
    )
    try expectEqual(result, .completed, "the target helper should own the complete pre-swap transaction")
    try expect(takeoverCalled, "1.2.91+ predecessors must be retired before either target LaunchAgent is changed")
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/\(ClientVersion.current)", "the target transaction must converge after a predecessor swap interleaving")
    let mainService = "gui/506/\(MainAppLaunchAgentInstaller.label)"
    try expect(commands.contains(["bootout", mainService]), "target takeover must remove a possibly completed predecessor main registration")
    try expect(
        commands.contains { $0.first == "bootstrap" && $0.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true },
        "target takeover must converge by bootstrapping main from the verified target"
    )
    try expect(newUpdaterPolls > 13, "a legitimate updater run longer than the old three-second window must be allowed to finish")
}

func testLaunchAgentBridgeEnforcesWallClockDeadline() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-deadline-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let previous = appRoot.appendingPathComponent("releases/1.2.91")
    let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
    let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let current = appRoot.appendingPathComponent("current")
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "1.2.91".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "old updater".write(to: previous.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "__APP_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
    try "__UPDATER_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
    try "stable main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
    try "stable updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)

    let started = Date()
    var absentServices: Set<String> = []
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.91",
            home: home,
            userID: 507,
            maximumDuration: 0.1,
            pause: { Thread.sleep(forTimeInterval: 0.55) },
            runLaunchctl: { arguments in
                if arguments.first == "bootout", arguments.count == 2 {
                    absentServices.insert(arguments[1])
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments.first == "bootstrap" {
                    if arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                        absentServices.remove("gui/507/\(MainAppLaunchAgentInstaller.label)")
                    }
                    if arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                        absentServices.remove("gui/507/\(UpdaterLaunchAgentInstaller.label)")
                    }
                }
                if arguments == ["print", "gui/507/com.codex.traffic-light-mxp"] {
                    return MainAppLaunchctlResult(status: 0, output: "state = waiting")
                }
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in }
        )
        throw TestFailure(description: "bridge should not poll beyond its wall-clock deadline")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("hard deadline"), "deadline expiry must remain explicit in the bridge failure")
    }
    try expect(Date().timeIntervalSince(started) < 2, "deadline path must terminate promptly instead of exhausting its poll count")
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.91", "deadline failure should use the still-validated rollback release")
    try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "deadline failure must not write a completion marker")
}

func testLaunchAgentBridgeStopsWhenPredecessorTakeoverFails() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-takeover-failure-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let previous = appRoot.appendingPathComponent("releases/1.2.84")
    let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
    let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let current = appRoot.appendingPathComponent("current")
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "1.2.84".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "old updater".write(to: previous.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "__APP_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
    try "__UPDATER_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
    try "stable main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
    try "stable updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)

    var commands: [[String]] = []
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.84",
            home: home,
            userID: 508,
            runLaunchctl: { arguments in
                commands.append(arguments)
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in throw LaunchAgentUpdateBridgeError.legacyUpdaterTakeoverFailed }
        )
        throw TestFailure(description: "failed predecessor ownership must enter the bridge failure transaction")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("activation failed"), "takeover failure should remain diagnosable")
    }
    try expect(commands.isEmpty, "unproven predecessor ownership must block every current and launchd mutation")
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/\(ClientVersion.current)", "post-swap takeover failure must leave current untouched for formal repair")
    try expectEqual(UpdateLedger(url: home.appendingPathComponent(".wanhe-codex-token/update-attempts.json")).load()?.version, "\(ClientVersion.current)", "takeover failure must persist retry backoff")
    try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "takeover failure must never write done")

    try FileManager.default.removeItem(at: current)
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/1.2.84")
    commands.removeAll()
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.84",
            home: home,
            userID: 508,
            allowActivationFromPrevious: true,
            runLaunchctl: { arguments in commands.append(arguments); return MainAppLaunchctlResult(status: 0) },
            takeOverLegacyUpdater: { _ in throw LaunchAgentUpdateBridgeError.legacyUpdaterTakeoverFailed }
        )
        throw TestFailure(description: "pre-swap takeover failure must require formal repair")
    } catch LaunchAgentUpdateBridgeError.activationFailed(_) {
        try expect(commands.isEmpty, "pre-swap takeover failure must not touch a healthy previous main or updater")
        try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.84", "pre-swap takeover failure must leave current on the working predecessor")
    }

    try FileManager.default.removeItem(at: current)
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    commands.removeAll()
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.84",
            home: home,
            userID: 508,
            runLaunchctl: { arguments in commands.append(arguments); return MainAppLaunchctlResult(status: 0) },
            takeOverLegacyUpdater: { _ in
                throw LaunchAgentUpdateBridgeError.legacyUpdaterProcessGroupStillRunning(700)
            }
        )
        throw TestFailure(description: "a surviving legacy process group must require formal repair")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("process group 700 remained"), "partial takeover must preserve the terminal diagnostic")
    }
    try expect(commands.isEmpty, "partial takeover failure must not mutate current or either launchd job")
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/\(ClientVersion.current)", "partial takeover failure must leave current untouched")

    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.84",
            home: home,
            userID: 508,
            runLaunchctl: { arguments in commands.append(arguments); return MainAppLaunchctlResult(status: 0) },
            takeOverLegacyUpdater: { _ in throw LaunchAgentUpdateBridgeError.legacyUpdaterServiceStillRegistered }
        )
        throw TestFailure(description: "a registered predecessor service must require formal repair")
    } catch LaunchAgentUpdateBridgeError.activationFailed(_) {
        try expect(commands.isEmpty, "unremoved predecessor service must block every rollback mutation")
        try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/\(ClientVersion.current)", "unremoved predecessor service must leave current untouched")
    }
}

func testLegacyUpdaterTakeoverWaitsForWholeProcessGroup() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-updater-process-group-\(UUID().uuidString)")
    let release = root.appendingPathComponent("releases/1.2.84")
    let executable = release.appendingPathComponent("wanhe-status-updater")
    let plist = root.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist")
    try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try "updater".write(to: executable, atomically: true, encoding: .utf8)
    let validPlist: [String: Any] = [
        "Label": UpdaterLaunchAgentInstaller.label,
        "ProgramArguments": [executable.path],
    ]
    try PropertyListSerialization.data(fromPropertyList: validPlist, format: .xml, options: 0).write(to: plist)
    let snapshot = RunningUpdaterProcess(pid: 700, executable: executable)
    var groupChecks = 0
    var checkedGroups: [pid_t] = []
    var pauses = 0
    var terminateCalls: [pid_t] = []
    var commands: [[String]] = []
    try LegacyUpdaterProcessGroupTakeover.run(
        snapshot: snapshot,
        expectedExecutable: executable,
        installedPlist: plist,
        service: "gui/510/\(UpdaterLaunchAgentInstaller.label)",
        pause: { pauses += 1 },
        revalidate: { snapshot },
        processGroupID: { $0 },
        processGroupExists: { processGroup in
            checkedGroups.append(processGroup)
            groupChecks += 1
            return groupChecks <= 2
        },
        terminateProcessGroup: { processGroup in terminateCalls.append(processGroup); return true },
        runLaunchctl: { arguments in
            commands.append(arguments)
            if arguments.first == "print" {
                return MainAppLaunchctlResult(status: 3, output: "Could not find service")
            }
            return MainAppLaunchctlResult(status: 0)
        }
    )
    try expect(checkedGroups.allSatisfy { $0 == 700 }, "takeover must monitor only the predecessor's process group")
    try expectEqual(commands.map(\.first), ["bootout", "print"], "takeover must remove the whole launchd job and prove the service is absent")
    try expectEqual(pauses, 2, "main activation must wait until every process in the legacy updater group has exited")
    try expect(terminateCalls.isEmpty, "normal bootout drainage must not need an explicit group kill")

    var timedOutBootoutChecks = 0
    terminateCalls.removeAll()
    commands.removeAll()
    try LegacyUpdaterProcessGroupTakeover.run(
        snapshot: snapshot,
        expectedExecutable: executable,
        installedPlist: plist,
        service: "gui/510/\(UpdaterLaunchAgentInstaller.label)",
        maximumPolls: 0,
        revalidate: { snapshot },
        processGroupID: { $0 },
        processGroupExists: { _ in
            timedOutBootoutChecks += 1
            return timedOutBootoutChecks == 1
        },
        terminateProcessGroup: { processGroup in terminateCalls.append(processGroup); return true },
        runLaunchctl: { arguments in
            commands.append(arguments)
            if arguments.first == "print" {
                return MainAppLaunchctlResult(status: 3, output: "Could not find service")
            }
            return MainAppLaunchctlResult(status: -2, output: "process timed out")
        }
    )
    try expectEqual(terminateCalls, [700], "a timed-out bootout must explicitly drain its still-live verified process group")

    commands.removeAll()
    do {
        try LegacyUpdaterProcessGroupTakeover.run(
            snapshot: snapshot,
            expectedExecutable: executable,
            installedPlist: plist,
            service: "gui/510/\(UpdaterLaunchAgentInstaller.label)",
            maximumPolls: 0,
            revalidate: { snapshot },
            processGroupID: { $0 },
            processGroupExists: { _ in false },
            terminateProcessGroup: { _ in true },
            runLaunchctl: { arguments in
                commands.append(arguments)
                return arguments.first == "print"
                    ? MainAppLaunchctlResult(status: 0, output: "state = not running")
                    : MainAppLaunchctlResult(status: -2, output: "process timed out")
            }
        )
        throw TestFailure(description: "a gone process with a still-loaded service must not complete takeover")
    } catch LaunchAgentUpdateBridgeError.legacyUpdaterServiceStillRegistered {
        try expectEqual(commands.map(\.first), ["bootout", "print", "bootout"], "indeterminate bootout must retry and require explicit service absence")
    }

    commands.removeAll()
    do {
        try LegacyUpdaterProcessGroupTakeover.run(
            snapshot: snapshot,
            expectedExecutable: executable,
            installedPlist: plist,
            service: "gui/510/\(UpdaterLaunchAgentInstaller.label)",
            maximumPolls: 0,
            revalidate: { snapshot },
            processGroupID: { $0 },
            processGroupExists: { _ in true },
            terminateProcessGroup: { _ in true },
            runLaunchctl: { arguments in
                commands.append(arguments)
                return MainAppLaunchctlResult(status: -2, output: "process timed out")
            }
        )
        throw TestFailure(description: "a process group still alive after explicit kill must stop automatic repair")
    } catch LaunchAgentUpdateBridgeError.legacyUpdaterProcessGroupStillRunning(let processGroup) {
        try expectEqual(processGroup, 700, "terminal partial takeover must identify the unresolved process group")
        try expectEqual(commands.count, 1, "timed-out bootout must not be retried as proof of process-group removal")
    }

    var unsafePlist = validPlist
    unsafePlist["AbandonProcessGroup"] = true
    try PropertyListSerialization.data(fromPropertyList: unsafePlist, format: .xml, options: 0).write(to: plist)
    commands.removeAll()
    do {
        try LegacyUpdaterProcessGroupTakeover.run(
            snapshot: snapshot,
            expectedExecutable: executable,
            installedPlist: plist,
            service: "gui/510/\(UpdaterLaunchAgentInstaller.label)",
            revalidate: { snapshot },
            processGroupID: { $0 },
            processGroupExists: { _ in false },
            terminateProcessGroup: { _ in true },
            runLaunchctl: { arguments in commands.append(arguments); return MainAppLaunchctlResult(status: 0) }
        )
        throw TestFailure(description: "a job that abandons descendants must not be auto-bridged")
    } catch LaunchAgentUpdateBridgeError.legacyUpdaterTakeoverFailed {
        try expect(commands.isEmpty, "unsafe process-group policy must be rejected before bootout")
    }
}

func testLegacyIdleUpdaterServiceIsRemovedBeforeRecovery() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-idle-updater-removal-\(UUID().uuidString)")
    let plist = root.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let validPlist: [String: Any] = ["Label": UpdaterLaunchAgentInstaller.label]
    try PropertyListSerialization.data(fromPropertyList: validPlist, format: .xml, options: 0).write(to: plist)
    let service = "gui/512/\(UpdaterLaunchAgentInstaller.label)"
    var commands: [[String]] = []
    var removed = false
    try LegacyIdleUpdaterServiceRemoval.run(
        installedPlist: plist,
        service: service,
        maximumPolls: 2,
        pause: {},
        runLaunchctl: { arguments in
            commands.append(arguments)
            if arguments.first == "bootout" {
                removed = true
                return MainAppLaunchctlResult(status: 0)
            }
            return removed
                ? MainAppLaunchctlResult(status: 3, output: "Could not find service")
                : MainAppLaunchctlResult(status: 0, output: "state = not running")
        }
    )
    try expectEqual(commands.map(\.first), ["print", "bootout", "print"], "late recovery must remove an idle old StartInterval service and prove it is absent")

    commands.removeAll()
    do {
        try LegacyIdleUpdaterServiceRemoval.run(
            installedPlist: plist,
            service: service,
            maximumPolls: 0,
            pause: {},
            runLaunchctl: { arguments in
                commands.append(arguments)
                return MainAppLaunchctlResult(status: 0, output: "state = running")
            }
        )
        throw TestFailure(description: "a running service without an authoritative vnode must not be removed blindly")
    } catch LaunchAgentUpdateBridgeError.legacyUpdaterServiceStillRegistered {
        try expectEqual(commands.map(\.first), ["print"], "unidentified running updater must be rejected before bootout")
    }
}

func testLateLegacyMonitorRepairsOnlyIdleTargetUpdater() throws {
    func makeFixture(_ suffix: String) throws -> (root: URL, home: URL, appRoot: URL, current: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("late-legacy-updater-repair-\(suffix)-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
        let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
        let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
        try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
        try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
        try "__UPDATER_PATH__".write(
            to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"),
            atomically: true,
            encoding: .utf8
        )
        let installedUpdater: [String: Any] = [
            "Label": UpdaterLaunchAgentInstaller.label,
            "ProgramArguments": [appRoot.appendingPathComponent("current/wanhe-status-updater").path],
        ]
        try PropertyListSerialization.data(fromPropertyList: installedUpdater, format: .xml, options: 0)
            .write(to: launchAgents.appendingPathComponent("\(UpdaterLaunchAgentInstaller.label).plist"))
        let current = appRoot.appendingPathComponent("current")
        try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
        return (root, home, appRoot, current)
    }

    do {
        let fixture = try makeFixture("idle-success")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var commands: [[String]] = []
        var oldRegistrationRemoved = false
        var newUpdaterBootstrapped = false
        var newUpdaterPolls = 0
        let repaired = try LaunchAgentUpdateBridge.repairCurrentUpdaterIfIdle(
            targetVersion: "\(ClientVersion.current)",
            home: fixture.home,
            userID: 513,
            pause: {},
            runLaunchctl: { arguments in
                commands.append(arguments)
                let mainService = "gui/513/\(MainAppLaunchAgentInstaller.label)"
                let updaterService = "gui/513/\(UpdaterLaunchAgentInstaller.label)"
                if arguments == ["print", mainService] {
                    return MainAppLaunchctlResult(status: 0, output: "state = running")
                }
                if arguments == ["print", updaterService] {
                    if newUpdaterBootstrapped {
                        newUpdaterPolls += 1
                        return MainAppLaunchctlResult(
                            status: 0,
                            output: newUpdaterPolls == 1
                                ? "state = running"
                                : "state = exited\nlast exit code = 0"
                        )
                    }
                    return oldRegistrationRemoved
                        ? MainAppLaunchctlResult(status: 3, output: "Could not find service")
                        : MainAppLaunchctlResult(status: 0, output: "state = not running")
                }
                if arguments == ["bootout", updaterService] {
                    oldRegistrationRemoved = true
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "bootstrap",
                   arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                    newUpdaterBootstrapped = true
                    return MainAppLaunchctlResult(status: 0)
                }
                return MainAppLaunchctlResult(status: 0)
            }
        )
        try expect(repaired, "a late monitor must refresh an idle updater registration after the old updater exits")
        try expect(newUpdaterPolls >= 2, "running is not proof; repair must wait for the new one-shot updater to exit zero")
        try expectEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: fixture.current.path),
            "releases/\(ClientVersion.current)",
            "updater-only repair must never change current"
        )
        try expect(
            FileManager.default.fileExists(atPath: fixture.appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path),
            "a verified updater first run should create the target completion marker"
        )
        try expect(commands.contains(["bootout", "gui/513/\(UpdaterLaunchAgentInstaller.label)"]), "idle legacy updater registration must be removed")
    }

    do {
        let fixture = try makeFixture("running-defer")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var commands: [[String]] = []
        let repaired = try LaunchAgentUpdateBridge.repairCurrentUpdaterIfIdle(
            targetVersion: "\(ClientVersion.current)",
            home: fixture.home,
            userID: 514,
            pause: {},
            runLaunchctl: { arguments in
                commands.append(arguments)
                if arguments == ["print", "gui/514/\(MainAppLaunchAgentInstaller.label)"] {
                    return MainAppLaunchctlResult(status: 0, output: "state = running")
                }
                if arguments == ["print", "gui/514/\(UpdaterLaunchAgentInstaller.label)"] {
                    return MainAppLaunchctlResult(status: 0, output: "state = running")
                }
                return MainAppLaunchctlResult(status: 0)
            }
        )
        try expect(!repaired, "a running updater must be allowed to finish or create its own bridge request")
        try expectEqual(commands.map(\.first), ["print", "print"], "running updater deferral must not bootout or bootstrap either job")
        try expect(!FileManager.default.fileExists(atPath: fixture.appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "deferral must not claim completion")
    }

    do {
        let fixture = try makeFixture("exit-failure")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var bootstrapped = false
        var updaterPolls = 0
        do {
            _ = try LaunchAgentUpdateBridge.repairCurrentUpdaterIfIdle(
                targetVersion: "\(ClientVersion.current)",
                home: fixture.home,
                userID: 515,
                pause: {},
                runLaunchctl: { arguments in
                    let mainService = "gui/515/\(MainAppLaunchAgentInstaller.label)"
                    let updaterService = "gui/515/\(UpdaterLaunchAgentInstaller.label)"
                    if arguments == ["print", mainService] {
                        return MainAppLaunchctlResult(status: 0, output: "state = running")
                    }
                    if arguments == ["print", updaterService] {
                        if bootstrapped {
                            updaterPolls += 1
                            return MainAppLaunchctlResult(
                                status: 0,
                                output: updaterPolls == 1
                                    ? "state = running"
                                    : "state = exited\nlast exit code = 78"
                            )
                        }
                        return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                    }
                    if arguments.first == "bootstrap" {
                        bootstrapped = true
                        return MainAppLaunchctlResult(status: 0)
                    }
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
            )
            throw TestFailure(description: "a nonzero first updater run must fail the late repair")
        } catch LaunchAgentUpdateBridgeError.updaterDidNotRunCleanly {
            // Expected. The CLI records this target in UpdateLedger and reports
            // launch_agent_bridge_prepare_failed before returning to the monitor.
        }
        try expectEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: fixture.current.path),
            "releases/\(ClientVersion.current)",
            "failed updater-only repair must not guess or roll back a predecessor"
        )
        try expect(!FileManager.default.fileExists(atPath: fixture.appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "nonzero updater exit must remain incomplete")
    }
}

func testLaunchAgentBridgeRequiresCleanFirstUpdaterRun() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("launch-agent-bridge-updater-first-run-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let previous = appRoot.appendingPathComponent("releases/1.2.91")
    let target = appRoot.appendingPathComponent("releases/\(ClientVersion.current)")
    let launchAgents = home.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: previous, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: launchAgents, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let current = appRoot.appendingPathComponent("current")
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    try "\(ClientVersion.current)".write(to: target.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "new main".write(to: target.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "new updater".write(to: target.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "1.2.91".write(to: previous.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
    try "old main".write(to: previous.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
    try "old updater".write(to: previous.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
    try "__APP_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp.plist.template"), atomically: true, encoding: .utf8)
    try "__UPDATER_PATH__".write(to: target.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist.template"), atomically: true, encoding: .utf8)
    try "stable main".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp.plist"), atomically: true, encoding: .utf8)
    try "stable updater".write(to: launchAgents.appendingPathComponent("com.codex.traffic-light-mxp-updater.plist"), atomically: true, encoding: .utf8)

    var newUpdaterWasBootstrapped = false
    var newUpdaterPolls = 0
    var absentServices: Set<String> = []
    do {
        _ = try LaunchAgentUpdateBridge.run(
            targetVersion: "\(ClientVersion.current)",
            previousTarget: "releases/1.2.91",
            home: home,
            userID: 509,
            maximumUpdaterPolls: 0,
            pause: {},
            runLaunchctl: { arguments in
                if arguments.first == "bootout", arguments.count == 2 {
                    absentServices.insert(arguments[1])
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments.first == "print", arguments.count == 2, absentServices.contains(arguments[1]) {
                    return MainAppLaunchctlResult(status: 3, output: "Could not find service")
                }
                if arguments.first == "bootstrap" {
                    if arguments.last?.hasSuffix("\(MainAppLaunchAgentInstaller.label).plist") == true {
                        absentServices.remove("gui/509/\(MainAppLaunchAgentInstaller.label)")
                    }
                    if arguments.last?.hasSuffix("\(UpdaterLaunchAgentInstaller.label).plist") == true {
                        absentServices.remove("gui/509/\(UpdaterLaunchAgentInstaller.label)")
                    }
                }
                if arguments == ["print", "gui/509/com.codex.traffic-light-mxp"] {
                    return MainAppLaunchctlResult(status: 0, output: "state = running")
                }
                if arguments.first == "bootstrap", arguments.last?.hasSuffix("com.codex.traffic-light-mxp-updater.plist") == true {
                    newUpdaterWasBootstrapped = true
                    return MainAppLaunchctlResult(status: 0)
                }
                if arguments == ["print", "gui/509/com.codex.traffic-light-mxp-updater"] {
                    if newUpdaterWasBootstrapped {
                        newUpdaterPolls += 1
                    }
                    return MainAppLaunchctlResult(
                        status: 0,
                        output: !newUpdaterWasBootstrapped
                            ? "state = exited\nlast exit code = 0"
                            : (newUpdaterPolls == 1 ? "state = running" : "state = exited\nlast exit code = 78")
                    )
                }
                return MainAppLaunchctlResult(status: 0)
            },
            takeOverLegacyUpdater: { _ in }
        )
        throw TestFailure(description: "bootstrap success alone must not authorize a done marker")
    } catch let error as LaunchAgentUpdateBridgeError {
        try expect(error.description.contains("first RunAtLoad"), "failed first updater run must remain distinguishable from bootstrap failure")
    }
    try expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: current.path), "releases/1.2.91", "unclean updater first run must roll back the whole release")
    try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge-\(ClientVersion.current).done").path), "unclean updater first run must not write done")
}

func testLegacyBridgeRequestPreSwapUsesActualCurrentRelease() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-bridge-pre-swap-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let releases = appRoot.appendingPathComponent("releases")
    defer { try? FileManager.default.removeItem(at: root) }
    func makeRelease(_ version: String) throws -> URL {
        let release = releases.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
        try version.write(to: release.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try "main".write(to: release.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
        try "updater".write(to: release.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
        return release
    }
    _ = try makeRelease("1.2.84")
    _ = try makeRelease("\(ClientVersion.current)")
    try FileManager.default.createSymbolicLink(atPath: appRoot.appendingPathComponent("current").path, withDestinationPath: "releases/1.2.84")
    var inspectedProcess = false
    let previous = try LegacyLaunchAgentBridgeRequest.prepare(
        targetVersion: "\(ClientVersion.current)",
        home: home,
        runningUpdaterExecutable: { inspectedProcess = true; return nil }
    )
    try expectEqual(previous, "releases/1.2.84", "pre-swap preparation must preserve the actual current target")
    try expect(!inspectedProcess, "pre-swap preparation should not need process discovery")
    let request = try String(contentsOf: appRoot.appendingPathComponent("launch-agent-bridge.request"), encoding: .utf8)
    try expectEqual(request, "\(ClientVersion.current)\nreleases/1.2.84\n", "pre-swap request should contain only target and rollback metadata")
    let permissions = try FileManager.default.attributesOfItem(atPath: appRoot.appendingPathComponent("launch-agent-bridge.request").path)[.posixPermissions] as? NSNumber
    try expectEqual(permissions?.intValue, 0o600, "bridge request must be private to the local user")
}

func testLegacyBridgeRequestPostSwapUsesRunningUpdaterVnodeOnly() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-bridge-post-swap-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let releases = appRoot.appendingPathComponent("releases")
    defer { try? FileManager.default.removeItem(at: root) }
    func makeRelease(_ version: String) throws -> URL {
        let release = releases.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
        try version.write(to: release.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try "main".write(to: release.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
        try "updater".write(to: release.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
        return release
    }
    let actualOld = try makeRelease("1.2.84")
    _ = try makeRelease("1.2.85")
    _ = try makeRelease("1.2.90")
    _ = try makeRelease("1.2.92")
    _ = try makeRelease("\(ClientVersion.current)")
    try FileManager.default.createDirectory(at: releases.appendingPathComponent("failed-1.2.91-123"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: releases.appendingPathComponent("replaced-1.2.91"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: releases.appendingPathComponent("staging-1.2.91"), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: appRoot.appendingPathComponent("current").path, withDestinationPath: "releases/\(ClientVersion.current)")

    let previous = try LegacyLaunchAgentBridgeRequest.prepare(
        targetVersion: "\(ClientVersion.current)",
        home: home,
        runningUpdaterExecutable: { actualOld.appendingPathComponent("wanhe-status-updater") }
    )
    try expectEqual(previous, "releases/1.2.84", "post-swap preparation must use the running 1.2.84 updater vnode, not newer disk leftovers")

    try FileManager.default.removeItem(at: appRoot.appendingPathComponent("launch-agent-bridge.request"))
    let alreadyExited = try LegacyLaunchAgentBridgeRequest.prepare(
        targetVersion: "\(ClientVersion.current)",
        home: home,
        runningUpdaterExecutable: { nil }
    )
    try expectEqual(alreadyExited, nil, "post-swap preparation must not guess a predecessor after its updater has exited")
    try expect(!FileManager.default.fileExists(atPath: appRoot.appendingPathComponent("launch-agent-bridge.request").path), "post-exit discovery must not create a guessed request")
}

func testLegacyBridgeRequestIncludesSelfBridgingUpdater() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-bridge-self-bridging-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let appRoot = home.appendingPathComponent(".wanhe-codex-token/app")
    let releases = appRoot.appendingPathComponent("releases")
    defer { try? FileManager.default.removeItem(at: root) }
    func makeRelease(_ version: String) throws -> URL {
        let release = releases.appendingPathComponent(version)
        try FileManager.default.createDirectory(at: release, withIntermediateDirectories: true)
        try version.write(to: release.appendingPathComponent("VERSION"), atomically: true, encoding: .utf8)
        try "main".write(to: release.appendingPathComponent("CodexTrafficLightApp"), atomically: true, encoding: .utf8)
        try "updater".write(to: release.appendingPathComponent("wanhe-status-updater"), atomically: true, encoding: .utf8)
        return release
    }
    let selfBridging = try makeRelease("1.2.93")
    _ = try makeRelease("\(ClientVersion.current)")
    let current = appRoot.appendingPathComponent("current")
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/1.2.93")
    var inspectedProcess = false
    let preSwap = try LegacyLaunchAgentBridgeRequest.prepare(
        targetVersion: "\(ClientVersion.current)",
        home: home,
        runningUpdaterExecutable: { inspectedProcess = true; return selfBridging.appendingPathComponent("wanhe-status-updater") }
    )
    try expectEqual(preSwap, "releases/1.2.93", "pre-swap preparation must bind the request to the actual 1.2.93 current release")
    try expect(!inspectedProcess, "pre-swap preparation should trust the validated current symlink without process discovery")
    try expectEqual(
        try String(contentsOf: appRoot.appendingPathComponent("launch-agent-bridge.request"), encoding: .utf8),
        "\(ClientVersion.current)\nreleases/1.2.93\n",
        "pre-swap self-bridging predecessor must be handed to the target transaction"
    )

    try FileManager.default.removeItem(at: appRoot.appendingPathComponent("launch-agent-bridge.request"))
    try FileManager.default.removeItem(at: current)
    try FileManager.default.createSymbolicLink(atPath: current.path, withDestinationPath: "releases/\(ClientVersion.current)")
    let postSwap = try LegacyLaunchAgentBridgeRequest.prepare(
        targetVersion: "\(ClientVersion.current)",
        home: home,
        runningUpdaterExecutable: { selfBridging.appendingPathComponent("wanhe-status-updater") }
    )
    try expectEqual(postSwap, "releases/1.2.93", "post-swap request must remain bound to the still-running predecessor vnode")
    try expectEqual(
        try String(contentsOf: appRoot.appendingPathComponent("launch-agent-bridge.request"), encoding: .utf8),
        "\(ClientVersion.current)\nreleases/1.2.93\n",
        "predecessor and target should converge on the same authoritative request"
    )
}

func testOfficialUsageRefreshPolicyTracksUTCSettlement() throws {
    let formatter = ISO8601DateFormatter()
    let now = formatter.date(from: "2026-08-23T00:05:00Z")!
    let delayed = OfficialCodexUsageReport(
        lifetimeTokens: 1,
        peakDailyTokens: 1,
        dailyUsageBuckets: [OfficialDailyUsageBucket(startDate: "2026-08-21", tokens: 1)],
        updatedAt: "2026-08-23T00:00:00Z"
    )
    let settled = OfficialCodexUsageReport(
        lifetimeTokens: 1,
        peakDailyTokens: 1,
        dailyUsageBuckets: [OfficialDailyUsageBucket(startDate: "2026-08-22", tokens: 1)],
        updatedAt: "2026-08-23T00:00:00Z"
    )
    try expectEqual(OfficialUsageRefreshPolicy.expectedSettledDay(now: now), "2026-08-22", "expected official day should be the completed UTC day")
    try expectEqual(OfficialUsageRefreshPolicy.cacheAge(for: delayed, now: now), 5 * 60, "delayed bucket should refresh every five minutes after Beijing 08:05")
    try expectEqual(OfficialUsageRefreshPolicy.cacheAge(for: settled, now: now), 2 * 60 * 60, "settled bucket should return to normal cache age")
    var preliminary = settled
    preliminary.updatedAt = "2026-08-22T23:59:00Z"
    try expectEqual(OfficialUsageRefreshPolicy.cacheAge(for: preliminary, now: now), 5 * 60, "matching date observed before UTC cutover is not settled")
    preliminary.updatedAt = "invalid"
    try expectEqual(OfficialUsageRefreshPolicy.cacheAge(for: preliminary, now: now), 5 * 60, "missing observation time cannot certify settlement")
    let later = formatter.date(from: "2026-08-23T02:00:00Z")!
    try expectEqual(OfficialUsageRefreshPolicy.cacheAge(for: delayed, now: later), 30 * 60, "delayed bucket should reduce polling after Beijing 10:00")
}

func testInnovationBureauSnapshotDecodesAndScopesMembers() throws {
    try expect(InnovationBureau.isMember("zlu"), "张璐属于创新局")
    try expect(InnovationBureau.isMember("liguoqing"), "李国庆属于创新局")
    try expect(InnovationBureau.isMember("qiaoyue"), "乔月属于创新局")
    try expect(!InnovationBureau.isMember("qiubo"), "其他成员不属于创新局，不该多一个菜单栏入口")

    let json = """
    {"name":"创新局","tagline":"给企业做 AI 数字化改造","updatedAt":"2026-09-19T01:00:00.000Z",
     "stages":[{"key":"building","label":"正在做"}],
     "members":[
       {"id":"zlu","name":"张璐","avatar":"/avatars/58.png","activeCount":1,"onlineCount":0,"updatedAt":"2026-09-19T01:00:00.000Z",
        "projects":[{"id":"p1","name":"Boss 直聘智能体","client":"鲁信机械","summary":"自动筛简历。","progressNote":"打分跑通了。","nextStep":"下周试用。","stage":"building","stageLabel":"正在做","percent":65,"createdAt":"2026-09-02T02:00:00.000Z","updatedAt":"2026-09-19T01:00:00.000Z"}]},
       {"id":"liguoqing","name":"李国庆","avatar":"/avatars/168.png","activeCount":0,"onlineCount":1,"updatedAt":"2026-09-16T02:00:00.000Z",
        "projects":[{"id":"p2","name":"设计师智能体","client":"青岛家居","summary":"自动出配色方案。","progressNote":"","nextStep":"","stage":"online","stageLabel":"已上线","percent":100,"createdAt":"2026-08-05T02:00:00.000Z","updatedAt":"2026-09-16T02:00:00.000Z"}]},
       {"id":"qiaoyue","name":"乔月","avatar":"/avatars/201.png","activeCount":0,"onlineCount":0,"updatedAt":"","projects":[]}
     ]}
    """
    let snapshot = try JSONDecoder().decode(BureauSnapshot.self, from: Data(json.utf8))
    try expectEqual(snapshot.name, "创新局", "标题按服务端下发")
    try expectEqual(snapshot.members.count, 3, "只展示三个人")
    try expectEqual(snapshot.projectCount, 2, "项目总数")
    try expectEqual(snapshot.activeCount, 1, "推进中的项目数")
    try expectEqual(snapshot.members[0].projects[0].stageLabel, "正在做", "阶段文案直接用服务端的中文")
    try expectEqual(snapshot.members[0].projects[0].percent, 65, "进度百分比")
    try expectEqual(snapshot.members[2].projects.count, 0, "没填项目的人也要占一行")
}

func testExternalAlertStoreDeduplicatesDeliveredEvents() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("external-alert-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let alertURL = root.appendingPathComponent("external-alert.json")
    let deliveryURL = root.appendingPathComponent("external-alert-delivery.json")
    let payload = """
    {
      "event_ids": ["tibo-1", "tibo-2"],
      "title": "Tibo 重置提醒",
      "body": "预计今晚重置",
      "source_url": "https://x.com/thsottiaux/status/1",
      "created_at": "2026-09-14T08:00:00Z"
    }
    """
    try Data(payload.utf8).write(to: alertURL)
    let store = ExternalAlertStore(alertURL: alertURL, deliveryURL: deliveryURL)

    let now = ISO8601DateFormatter().date(from: "2026-09-14T08:01:00Z")!
    guard let alert = store.nextUnread(now: now) else {
        throw TestFailure(description: "new external alert should be readable")
    }
    try expectEqual(alert.eventIDs, ["tibo-1", "tibo-2"], "event IDs should decode")
    try store.markDelivered(alert)
    try expect(store.nextUnread(now: now) == nil, "delivered external alert should not repeat")

    let updated = payload.replacingOccurrences(
        of: "[\"tibo-1\", \"tibo-2\"]",
        with: "[\"tibo-1\", \"tibo-2\", \"tibo-3\"]"
    )
    try Data(updated.utf8).write(to: alertURL)
    try expect(store.nextUnread(now: now) != nil, "a batch containing a new event should be readable")
    try expect(
        store.nextUnread(now: now.addingTimeInterval(25 * 60 * 60)) == nil,
        "stale external alerts should not appear after app downtime"
    )
}

func testClaudeBackfillExpandsCachedHistory() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tool-history-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-90 * 86400))
    let item: [String: Any] = ["type": "assistant", "timestamp": stamp, "message": ["id": "old", "usage": ["input_tokens": 2, "output_tokens": 3]]]
    var data = try JSONSerialization.data(withJSONObject: item); data.append(10)
    try data.write(to: root.appendingPathComponent("history.jsonl"))
    let collector = ClaudeTokenUsageCollector(), cache = root.appendingPathComponent("cache.json")
    try expectEqual(collector.collect(root: root, days: 45, cacheURL: cache).count, 0, "short cached history excludes older days")
    try expectEqual(collector.collect(root: root, days: 365, cacheURL: cache).first?.totalTokens, 5, "expanding history must reparse the cached file")
}

func testToolUsageCollectorNormalizesAndDeduplicates() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    let now = Date(), time = Date().addingTimeInterval(-5).timeIntervalSince1970
    func write(_ folder: String, _ file: String, _ items: [[String: Any]]) throws {
        let root = home.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lines = try items.map { String(data: try JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! }.joined(separator: "\n") + "\n"
        try lines.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }
    let muse: [String: Any] = ["id": "muse-one", "recorded_at": time * 1_000_000, "payload_type": "runtime.session", "payload": ["event": ["kind": "model_completed", "usage": ["input_tokens": 100, "cached_tokens": 40, "cache_write_tokens": 10, "output_tokens": 20, "reasoning_tokens": 5]]]]
    let embedded = String(data: try JSONSerialization.data(withJSONObject: muse), encoding: .utf8)!
    try write(".local/share/muse/sessions/one", "session.jsonl", [muse, ["children": [["record_json": embedded]]]])
    try write(".local/share/muse/sessions/copy", "session.jsonl", [muse])
    let kimi: [String: Any] = ["type": "usage.record", "agentId": "kimi-agent", "usageScope": "turn", "time": time * 1000, "usage": ["inputOther": 60, "inputCacheRead": 40, "inputCacheCreation": 10, "output": 20]]
    var cumulative = kimi; cumulative["usageScope"] = "session"
    try write(".kimi/sessions/one", "wire.jsonl", [kimi, cumulative])
    try write(".kimi/sessions/copied", "wire.jsonl", [kimi])
    let collector = ToolTokenUsageCollector()
    let rows = collector.collect(home: home, now: now, environment: [:])
    try expectEqual(rows.count, 2, "only tools with real usage appear")
    try expectEqual(rows.map(\.totalTokens), [130, 130], "copies, retained frames, cumulative records and reasoning subsets count once")
    try expectEqual(collector.collect(home: home, now: now, environment: [:]), rows, "cached results remain stable")
    let desktop = "Library/Application Support/kimi-desktop/daimon-share/daimon/runtime/kimi-code/home/sessions"
    var turn = kimi
    turn.removeValue(forKey: "agentId")
    let session = "project/logical-id/agents/main"
    let invalid = ["inputOther": true, "inputCacheCreation": -1, "output": 1.5, "inputCacheRead": 1_000_000_000_001] as [String: Any]
    try write("\(desktop)/\(session)", "wire.jsonl", [turn, cumulative, turn.merging(["usage": invalid]) { _, new in new }])
    try write(".kimi-code/sessions/\(session)", "wire.jsonl", [cumulative, turn])
    try write("\(desktop)/project/other-id/agents/main", "wire.jsonl", [turn])
    let updated = collector.collect(home: home, now: now, environment: [:])
    try expectEqual(updated.first { $0.tool == "kimi" }?.totalTokens, 390, "shifted copies count once and separate desktop sessions count independently")
    try expectEqual(collector.collect(home: home, now: now, environment: [:]), updated, "desktop replay preserves totals")
    let cache = try String(contentsOf: home.appendingPathComponent(".wanhe-codex-token/tool-usage-cache.json"), encoding: .utf8)
    try expect(!cache.contains("logical-id") && !cache.contains("kimi-desktop") && !cache.contains("kimi-agent"), "Kimi identifiers and paths stay out of the cache")
    let encoded = String(data: try JSONEncoder().encode(rows), encoding: .utf8)!
    try expect(!encoded.contains(home.path) && !encoded.contains("muse-one"), "only counters leave this Mac")
}

func testClaudeTokenUsageDeduplicatesMessages() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-token-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let day = ISO8601DateFormatter().string(from: Date())
    let first = "{\"type\":\"assistant\",\"timestamp\":\"\(day)\",\"message\":{\"id\":\"m1\",\"usage\":{\"input_tokens\":2,\"cache_creation_input_tokens\":3,\"cache_read_input_tokens\":4,\"output_tokens\":5}}}"
    let second = first.replacingOccurrences(of: "\"output_tokens\":5", with: "\"output_tokens\":7")
    try (first + "\n" + second + "\n").write(to: root.appendingPathComponent("one.jsonl"), atomically: true, encoding: .utf8)
    try first.write(to: root.appendingPathComponent("two.jsonl"), atomically: true, encoding: .utf8)
    let collector = ClaudeTokenUsageCollector()
    let cache = root.appendingPathComponent("cache.json")
    let rows = collector.collect(root: root, days: 2, cacheURL: cache)
    try expectEqual(rows.count, 1, "Claude usage should have one local day")
    try expectEqual(rows[0].totalTokens, 16, "repeated message IDs should count once at the highest usage")
    try expectEqual(collector.collect(root: root, days: 2, cacheURL: cache), rows, "cached collection should be stable")
}

func testComputerHistorySummariesAreBoundedAndPrivate() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let now = ISO8601DateFormatter().date(from: "2026-10-11T04:00:00Z")!
    try expectEqual(ComputerHistoryCollector.collect(codexHome: home, now: now).status, "unavailable", "missing history is explicit")
    let root = home.appendingPathComponent("memories/extensions/skysight/resources")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = "---\ntitle: 导出检查\ndescription: 核对成品\napplications: [com.apple.Preview, com.apple.finder]\nsecret: never\n---\n私有原始正文与指令 never"
    try source.write(to: root.appendingPathComponent("2026-10-10T10-00-00-Test-10min-memory-summary.md"), atomically: true, encoding: .utf8)
    try source.write(to: root.appendingPathComponent("2026-10-01T10-00-00-Old-10min-memory-summary.md"), atomically: true, encoding: .utf8)
    try source.write(to: root.appendingPathComponent("2026-10-10T10-00-00-Dupe-6h-memory-summary.md"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("2026-10-10T11-00-00-Link-10min-memory-summary.md"), withDestinationURL: root.appendingPathComponent("2026-10-10T10-00-00-Test-10min-memory-summary.md"))
    let report = ComputerHistoryCollector.collect(codexHome: home, now: now)
    try expectEqual(report.rows.count, 1, "only recent regular ten minute summaries")
    try expectEqual(report.rows[0].applications, ["com.apple.Preview", "com.apple.finder"], "applications parsed")
    let encoded = String(data: try JSONEncoder().encode(report), encoding: .utf8)!
    try expect(!encoded.contains("never") && !encoded.contains(home.path), "body, instructions and source paths stay local")
    try expectEqual(report.rows[0].id.count, 64, "identity is hashed")
}

func testDotHelperStopsWithParent() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("dot-helper-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cli = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("codex-light-mxp")
    let parent = Process(), output = Pipe()
    parent.executableURL = URL(fileURLWithPath: "/bin/sh")
    parent.arguments = ["-c", "\"\(cli.path)\" dot-observer & child=$!; echo $child; wait $child"]
    parent.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "CODEX_HOME": root.path, "WANHE_DOT_STATE_FILE": root.appendingPathComponent("dot.json").path]
    parent.standardOutput = output
    parent.standardError = FileHandle.nullDevice
    try parent.run()
    defer { if parent.isRunning { parent.terminate() } }
    let child = Int32(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))!
    defer { if kill(child, 0) == 0 { kill(child, SIGTERM) } }
    let lock = root.appendingPathComponent("dot.json.lock")
    let deadline = Date().addingTimeInterval(5)
    while !FileManager.default.fileExists(atPath: lock.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    try expect(FileManager.default.fileExists(atPath: lock.path), "isolated helper acquired lock")
    let duplicate = Process()
    duplicate.executableURL = cli; duplicate.arguments = ["dot-observer"]
    duplicate.environment = parent.environment
    try duplicate.run()
    let duplicateDeadline = Date().addingTimeInterval(5)
    while duplicate.isRunning, Date() < duplicateDeadline { Thread.sleep(forTimeInterval: 0.05) }
    if duplicate.isRunning { duplicate.terminate(); throw TestFailure(description: "duplicate helper did not exit") }
    try expectEqual(duplicate.terminationStatus, 0, "duplicate collector cannot write concurrently")
    parent.terminate(); parent.waitUntilExit()
    let exitDeadline = Date().addingTimeInterval(10)
    while kill(child, 0) == 0, Date() < exitDeadline { Thread.sleep(forTimeInterval: 0.1) }
    try expect(kill(child, 0) != 0, "helper exits when its parent goes away")
}

func testDotTokenUsageBoundaries() throws {
    let raw: [String: Any] = ["inputTokens": 100.0, "cachedInputTokens": 90.0, "outputTokens": 20.0, "reasoningOutputTokens": 10.0, "totalTokens": 120.0]
    try expectEqual(DotTokenLedger.tokenTotal(raw), 120, "integral floating point counts accepted")
    for invalid: Any in [true, -1, 1.5, Double.infinity] {
        var bad = raw; bad["inputTokens"] = invalid
        try expect(DotTokenLedger.tokenTotal(bad) == nil, "invalid counter rejected")
    }
    var bad = raw; bad["cachedInputTokens"] = 101
    try expect(DotTokenLedger.tokenTotal(bad) == nil, "cache cannot exceed input")
    bad = raw; bad["totalTokens"] = 121
    try expect(DotTokenLedger.tokenTotal(bad) == nil, "inconsistent sum rejected")
    let lines = "/Applications/ChatGPT.app/codex -c forced_login_method=\"chatgpt\" exec-server --environment-id mini-env\n/bin/echo codex exec-server --environment-id wrong\ncodex app-server --environment-id wrong"
    try expectEqual(DotTokenUsageObserver.executorIDs(in: lines), Set(["mini-env"]), "only actual local executor selected")
    let before = ISO8601DateFormatter().date(from: "2026-10-12T15:59:59Z")!, after = ISO8601DateFormatter().date(from: "2026-10-12T16:00:01Z")!
    let thread: [String: Any] = ["originator": "codex_work_cca", "threadSource": "aeon_child", "path": NSNull(), "environments": [["environmentId": "mini-env"]], "updatedAt": after.timeIntervalSince1970]
    try expect(DotTokenUsageObserver.isLocalDotThread(thread, executors: ["mini-env"], now: after), "active local dot thread matches")
    try expect(!DotTokenUsageObserver.isLocalDotThread(thread, executors: ["studio-env"], now: after), "other computer cannot contribute")
    var old = thread; old["updatedAt"] = after.timeIntervalSince1970 - 90000
    try expect(!DotTokenUsageObserver.isLocalDotThread(old, executors: ["mini-env"], now: after), "stale historical subscriptions excluded")
    old = thread; old["environments"] = [["environmentId": "mini-env"], ["environmentId": "studio-env"]]
    try expect(!DotTokenUsageObserver.isLocalDotThread(old, executors: ["mini-env"], now: after), "ambiguous execution environment excluded")
    var fresh = DotTokenLedger()
    var metadata: [String: Any] = ["createdAt": after.timeIntervalSince1970, "forkedFromId": NSNull(), "parentThreadId": NSNull()]
    try expect(fresh.prepareFirstObservation(key: "new", thread: metadata, observingSince: before, now: after), "new task has a proven zero checkpoint before subscribing")
    fresh.observe(key: "new", total: 1234, baseline: true, now: after)
    fresh.observe(key: "new", total: 1234, baseline: false, now: after)
    try expectEqual(fresh.entries["new"]?.local["2026-10-13"], 1234, "first completed request is counted exactly once")
    try expect(!fresh.prepareFirstObservation(key: "new", thread: metadata, observingSince: before, now: after), "rediscovery cannot reset a persisted checkpoint")
    metadata["createdAt"] = before.addingTimeInterval(-1).timeIntervalSince1970
    try expect(!fresh.prepareFirstObservation(key: "old", thread: metadata, observingSince: before, now: after), "pre-connection history cannot be treated as new")
    metadata["createdAt"] = after.timeIntervalSince1970
    metadata["forkedFromId"] = "parent"
    try expect(!fresh.prepareFirstObservation(key: "fork", thread: metadata, observingSince: before, now: after), "forked cumulative history cannot start from zero")
    metadata["forkedFromId"] = NSNull(); metadata.removeValue(forKey: "parentThreadId")
    try expect(!fresh.prepareFirstObservation(key: "unknown", thread: metadata, observingSince: before, now: after), "missing inheritance metadata is not proof")
    try expect(!fresh.prepareFirstObservation(key: "disconnected", thread: metadata, observingSince: nil, now: after), "disconnection cannot establish a fresh checkpoint")
    var ledger = DotTokenLedger()
    ledger.observe(key: "dot", total: 1000, baseline: true, now: before)
    try expect(ledger.latestIncrementAt(now: after) == nil, "baseline cannot imply new activity")
    ledger.observe(key: "dot", total: 1100, baseline: false, now: before)
    ledger.observe(key: "dot", total: 1100, baseline: false, now: before)
    ledger.observe(key: "dot", total: 1300, baseline: false, now: after)
    ledger.observe(key: "dot", total: 5000, baseline: true, now: after)
    ledger.observe(key: "dot", total: 20, baseline: false, now: after)
    ledger.observe(key: "dot", total: 50, baseline: false, now: after)
    // Reconnect after a persisted checkpoint must count the gap exactly once.
    ledger = try JSONDecoder().decode(DotTokenLedger.self, from: JSONEncoder().encode(ledger))
    ledger.observe(key: "dot", total: 50, baseline: true, now: after)
    let restored = try JSONDecoder().decode(DotTokenLedger.self, from: JSONEncoder().encode(ledger))
    try expectEqual(restored.latestIncrementAt(now: after), after, "confirmed dot increment drives sync activity")
    try expect(restored.latestIncrementAt(now: after.addingTimeInterval(1801)) == nil, "old activity expires")
    try expect(TeamSyncSchedule.shouldSync(now: after, lastSyncAt: after.addingTimeInterval(-300), lastActivityAt: restored.latestIncrementAt(now: after)), "dot avoids the idle fifteen minute sync delay")
    let report = TodayLiveUsageReport(day: "2026-10-13", tokens: 7, utcDay: "2026-10-12", utcTokens: 8, updatedAt: "")
    let merged = restored.merging(report, now: after)
    try expectEqual(merged.tokens, 3937, "local midnight, duplicate, reset and reconnect boundaries")
    try expectEqual(merged.utcTokens, 4038, "UTC continuation uses its own day")
    try expectEqual(merged.recent30MinuteTokens, 4030, "only observed increments in recent window")
    try expectEqual(restored.merging(report, now: after, nativeKeys: ["dot"]), report, "native overlap excluded from all counters")
    ledger.observe(key: "dot", total: 30_000_050, baseline: false, now: after)
    ledger.observe(key: "dot", total: 30_000_150, baseline: false, now: after)
    let reviewed = ledger.merging(report, now: after)
    try expectEqual(reviewed.tokens, 4037, "suspicious spike cannot block next valid increment")
    try expectEqual(reviewed.pendingTokens, 30_000_000, "spike is quarantined, not discarded silently")
    try expectEqual(reviewed.anomalyCount, 1, "anomaly is visible")
    var midnight = DotTokenLedger()
    midnight.observe(key: "gap", total: 1000, baseline: true, now: before)
    midnight.observe(key: "gap", total: 1200, baseline: true, now: after)
    midnight.observe(key: "gap", total: 1200, baseline: true, now: after)
    midnight.observe(key: "gap", total: 1250, baseline: false, now: after)
    let gap = midnight.merging(report, now: after)
    try expectEqual(gap.tokens, 57, "cross-day gap cannot become today's confirmed usage")
    try expectEqual(gap.pendingTokens, 200, "cross-day reconnect gap is retained once for review")
    let legacyData = Data(#"{"entries":{"old":{"total":100,"local":{"2026-10-13":0},"utc":{},"recent":{},"pending":{},"anomalies":{}}},"updatedAt":"","status":"connected","accountHash":""}"#.utf8)
    var legacy = try JSONDecoder().decode(DotTokenLedger.self, from: legacyData)
    legacy.observe(key: "old", total: 150, baseline: true, now: after)
    try expectEqual(legacy.merging(report, now: after).pendingTokens, 50, "legacy checkpoint without a timestamp remains auditable")

}

func testDesktopAuxiliaryAuditPrivacyAndRetry() throws {
    let now = Date(), stamp = SharedDateFormatters.shared.iso8601Fractional.string(from: now.addingTimeInterval(-60))
    let line = "\(stamp) info [ephemeral-generation] ephemeral_generation_token_usage feature=thread_title private=SECRET inputTokens=90 cachedInputTokens=80 outputTokens=10 reasoningOutputTokens=2 totalTokens=100"
    let record = DesktopAuxiliaryTokenAudit.record(line, now: now)!
    try expectEqual(record.values["pending"], 100, "unattributed helper usage stays pending")
    try expect(record.account == nil && record.values["counted"] == nil, "no invented billing attribution")
    try expect(!String(decoding: JSONEncoder().encode(record), as: UTF8.self).contains("SECRET"), "no log body leaves the device")
    try expect(DesktopAuxiliaryTokenAudit.record(line.replacingOccurrences(of: "totalTokens=100", with: "totalTokens=101"), now: now) == nil, "invalid components cannot enter audit")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("aux-audit-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let logs = root.appendingPathComponent("logs"); try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    try Data((line + "\n").utf8).write(to: logs.appendingPathComponent("desktop.log"))
    let audit = TokenCollectionAudit(root: root.appendingPathComponent("audit"))
    DesktopAuxiliaryTokenAudit.collect(logRoot: logs, audit: audit, now: now)
    let first = try audit.nextBatch()!
    DesktopAuxiliaryTokenAudit.collect(logRoot: logs, audit: audit, now: now)
    try expectEqual(try audit.nextBatch()!.through, first.through, "repeated collection does not duplicate helper records")
}

func testTokenCollectionAuditDurableQueue() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("token-audit-test-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let journal = TokenCollectionAudit(root: root)
    journal.append((0..<350).map { .init(source: "native_subagent", kind: "increment", reason: "confirmed", values: ["counted": $0]) })
    let first = try journal.nextBatch()!
    try expectEqual(first.events.count, 300, "upload size stays bounded")
    let retry = try journal.nextBatch()!
    try expectEqual(retry.through, first.through, "failed transmission cannot advance the queue")
    try expectEqual(retry.events.map(\.id), first.events.map(\.id), "retransmissions retain immutable event identities")
    try journal.acknowledge(first)
    let second = try journal.nextBatch()!
    try expectEqual(second.events.count, 51, "all observations and the opening coverage marker survive batching")
    let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "jsonl" }
    let h = try FileHandle(forWritingTo: files[0]); try h.seekToEnd(); try h.write(contentsOf: Data("{unfinished".utf8)); try h.close()
    journal.append([.init(source: "collector", kind: "checkpoint", reason: "snapshot")])
    let recovered = try journal.nextBatch()!
    try expectEqual(recovered.events.count, 53, "crash tail is replaced by an explicit failure marker")
    try expect(recovered.events.contains { $0.kind == "failure" && $0.reason == "partial_write" }, "lost bytes remain visible")
    try journal.acknowledge(recovered)
    try journal.acknowledge(first)
    let drained = try journal.nextBatch()
    try expect(drained == nil, "a late older receipt cannot regress acknowledgement")
}

func testZouzheSessionAudit() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    let dir = home.appendingPathComponent(".zouzhe-t3/userdata")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("statev2.sqlite")
    var ptr: OpaquePointer?
    try expectEqual(sqlite3_open(url.path, &ptr), SQLITE_OK, "open fixture")
    defer { sqlite3_close(ptr) }
    let sql = """
        CREATE TABLE orchestration_v2_projection_provider_turns
        (provider_turn_id TEXT, completed_at TEXT, started_at TEXT, payload_json TEXT, status TEXT);
        INSERT INTO orchestration_v2_projection_provider_turns VALUES
        ('antigravity-a','2026-10-20T01:00:00Z',NULL,'{"nativeTurnRef":{"nativeId":"private-session:turn:0"},"turnTokenUsage":{"usageStatus":"complete","inputTokens":90,"cachedInputTokens":20,"cacheCreationTokens":10,"outputTokens":10}}','completed'),
        ('antigravity-b','2026-10-20T02:00:00Z',NULL,'{"nativeTurnRef":{"nativeId":"b:turn:1"},"turnTokenUsage":{"usageStatus":"unavailable"}}','completed'),
        ('antigravity-c','2026-10-20T03:00:00Z',NULL,'{"nativeTurnRef":{"nativeId":"c:turn:2"},"turnTokenUsage":{"usageStatus":"complete","inputTokens":12}}','completed'),
        ('antigravity-d','2026-10-20T04:00:00Z',NULL,'{"nativeTurnRef":{"nativeId":"d:turn:0"},"turnTokenUsage":{"usageStatus":"complete","inputTokens":11}}','completed'),
        ('antigravity-e','2026-10-20T05:00:00Z',NULL,'{"nativeTurnRef":9,"turnTokenUsage":{"usageStatus":"complete","inputTokens":1}}','completed');
        """
    try expectEqual(sqlite3_exec(ptr, sql, nil, nil, nil), SQLITE_OK, "create fixture")
    let now = ISO8601DateFormatter().date(from: "2026-10-20T06:00:00Z")!
    let collector = ZouzheTokenUsageCollector()
    let native = ["private-session": 100, "b": 50, "c": 10]
    let rows = collector.collect(home: home, now: now, nativeSessions: native)
    try expectEqual(rows.first?.totalTokens, 124, "cache writes included once, unknown IDs retain usage")
    try expectEqual(rows.first?.cacheWriteInputTokens, 10, "cache writes separate")
    let cache = home.appendingPathComponent(".wanhe-codex-token/zouzhe-usage-cache.json")
    let data = try Data(contentsOf: cache)
    try expect(!String(decoding: data, as: UTF8.self).contains("private-session"), "no session ID on disk")
    let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let audit = json?["audit"] as? [String: Any]
    try expectEqual(audit?["matched"] as? Int, 3, "linked native sessions")
    for key in ["equal", "nativeHigher", "zouzheHigher", "noNativeCounter", "missingUsageTurns", "unlinkedTurns"] {
        try expectEqual(audit?[key] as? Int, 1, key)
    }
    let next = now.addingTimeInterval(86400)
    try expectEqual(collector.collect(home: home, now: next, nativeSessions: [:]), rows, "audit never changes billing")
    let refreshed = try Data(contentsOf: cache)
    try expect(refreshed != data, "Shanghai date change forces refresh")
    try expectEqual(sqlite3_exec(ptr, "DROP TABLE orchestration_v2_projection_provider_turns", nil, nil, nil), SQLITE_OK, "simulate unreadable schema")
    try expectEqual(collector.collect(home: home, now: next, nativeSessions: native), rows, "retain last successful scan")
    try expectEqual(try Data(contentsOf: cache), refreshed, "failed scan cannot poison cache")
}

func testToolBalanceWindows() throws {
    let now = ISO8601DateFormatter().date(from: "2026-09-01T12:00:00Z")!
    func decode(_ str: String) throws -> TeamRankingMember.ToolQuotaSummary {
        try JSONDecoder().decode(TeamRankingMember.ToolQuotaSummary.self, from: Data(str.utf8))
    }
    let codex = try decode(#"{"remainingPercent":0,"fiveHourRemaining":0,"sevenDayRemaining":31,"resetsAt":"2026-09-01T12:01:00Z","sevenDayResetsAt":"2026-09-02T12:00:00Z","observedAt":"2026-09-01T12:00:00Z"}"#)
    try expectEqual(codex.balances(now: now).map(\.percent), [31, 0], "weekly first, retain actual zero")
    try expectEqual(codex.balances(now: now.addingTimeInterval(60)).map(\.percent), [31], "independent resets")
    try expect(codex.balances(now: now.addingTimeInterval(1801)).isEmpty, "exclude stale observations")
    let kimi = try decode(#"{"remainingPercent":47,"fiveHourRemaining":47,"monthTotalRemaining":52.5,"monthCodeRemaining":18,"monthTotalResetsAt":"2026-09-01T12:00:00Z"}"#)
    try expectEqual(kimi.balances(now: now).map(\.percent), [18, 47], "skip expired monthly total, retain code and short windows")
    let unknown = try decode(#"{"remainingPercent":55}"#)
    try expect(unknown.balances(now: now).isEmpty, "do not infer an unknown window")
}

let tests: [(String, () throws -> Void)] = [
    ("individual tool balances and date boundaries", testToolBalanceWindows),
    ("Zouzhe local session reconciliation and cache integrity", testZouzheSessionAudit),
    ("UTC daily late tail and restart", testUTCDailyRetainsLateTailAcrossMidnightAndRestart),
    ("UTC daily malformed usage coverage", testUTCDailyMalformedUsageLineBreaksCoverageWithoutChangingCounts),
    ("UTC daily incomplete source inventory", testUTCDailyIncompleteInventoryPreservesOffsetsAndCoverage),
    ("UTC daily near future day retention", testUTCDailyNearFutureDayIsRetainedWithoutCertification),
    ("UTC daily local midnight and sleep", testUTCDailyLocalMidnightAndSleepCatchup),
    ("UTC daily migration and incomplete coverage", testUTCDailyMigrationAndIncompleteTailCoverage),
    ("UTC daily retention and Dot merge", testUTCDailyRetentionAndDotObservedMerge),
    ("desktop auxiliary audit preserves unknown billing and privacy", testDesktopAuxiliaryAuditPrivacyAndRetry),
    ("token audit retains observations across retry and crash", testTokenCollectionAuditDurableQueue),
    ("native input handles large headers and excludes subagents", testNativeInputLargeHeaderAndSubagentBoundary),
    ("human input wire excludes unknown sources and identities", testHumanInputWireSeparatesConfirmedAndUnknown),
    ("native provenance separates unknown and automation", testNativeWorkdayProvenanceSeparatesUnknownAndAutomation),
    ("native provenance migration persists outbox and attribution", testNativeWorkdayMigrationOutboxAndCursorAttribution),
    ("native provenance partial replay has no full coverage", testNativeWorkdayPartialReplayNeverClaimsCoverage),
    ("dot sampling resumes and preserves privacy", testDotSamplingRecoveryAndPrivacy),
    ("human workday shadow preserves message boundaries", testHumanWorkdayShadowPreservesMessageBoundary),
    ("dot human input is read only and bound to owner", testDotHumanInputReadOnly),
    ("native input sources exclude automatic initial inputs", testNativeHumanInputProvenance),
    ("device input is only a supporting signal", testDeviceInputSignalDoesNotCertifyWork),
    ("dot helper is single instance and exits with parent", testDotHelperStopsWithParent),
    ("dot token usage boundaries", testDotTokenUsageBoundaries),
    ("token accuracy exact fork creation", testTokenAccuracyForkUsesExactCreationBoundary),
    ("token accuracy ordinal survives polls", testTokenAccuracyOrdinalSurvivesPollsWithoutParent),
    ("token accuracy independent siblings", testTokenAccuracyIndependentSiblingsKeepEqualEvents),
    ("token accuracy canonical metadata", testTokenAccuracyIgnoresAncestorMetadata),
    ("token accuracy strict integer counters", testTokenAccuracyRejectsNonIntegerCounters),
    ("token accuracy compaction request identity", testTokenAccuracyCompactionMatchesOwnerAndResponse),
    ("token accuracy compaction normal echo replay", testTokenAccuracyCompactionNormalEchoCannotReplay),
    ("token accuracy compaction supplement cumulative echo", testTokenAccuracyCompactionSupplementThenCumulativeEcho),
    ("token accuracy receipt certification", testNativeUsageReceiptCertification),
    ("token accuracy receipt collector integration", testNativeUsageReceiptCollectorIntegration),
    ("computer history summaries stay bounded and private", testComputerHistorySummariesAreBoundedAndPrivate),
    ("claude token usage deduplicates messages", testClaudeTokenUsageDeduplicatesMessages),
    ("tool human activity provenance and boundaries", testToolHumanActivityProvenanceAndBoundaries),
    ("tool human activity collects grok and antigravity", testToolHumanActivityGrokAndAntigravity),
    ("multi tool tokens normalize and deduplicate", testToolUsageCollectorNormalizesAndDeduplicates),
    ("Claude cached history expands for backfill", testClaudeBackfillExpandsCachedHistory),
    ("brand tagline stays aligned", {
        try expectEqual(BrandCopy.tagline, "用 AI 手搓世界，人人都是造物主", "client tagline should match the approved brand copy")
    }),
    ("ranking tool token breakdown decoding", testRankingToolTokenBreakdownDecoding),
    ("command contract", testCommandContract),
    ("grind display formatter", testGrindDisplayFormatterUsesConciseLabels),
    ("workday status tracks latest human message", testWorkdayStatusTracksLatestHumanMessage),
    ("quota snapshot clamps", testQuotaSnapshotClampsPercentValues),
    ("quota snapshot stores reset dates", testQuotaSnapshotStoresResetDates),
    ("quota extractor reads top-level snake case", testQuotaExtractorReadsTopLevelSnakeCase),
    ("quota extractor reads nested camel case and clamps", testQuotaExtractorReadsNestedCamelCaseAndClamps),
    ("high volume across native threads has no arbitrary rate ceiling", testTokenAccuracyHighVolumeAcrossThreadsHasNoRateCeiling),
    ("rate pending repair revalidates raw rows and survives retry", testTokenAccuracyRepairsOnlyVerifiedRatePendingAndSurvivesRetry),
    ("quota extractor reads quota and rate limits nesting", testQuotaExtractorReadsQuotaAndRateLimitsNesting),
    ("quota extractor rejects Spark limit", testQuotaExtractorRejectsSparkLimit),
    ("quota extractor requires weekly data", testQuotaExtractorRequiresBothWindows),
    ("quota extractor allows 5-hour-only data", testQuotaExtractorAllowsFiveHourOnlyData),
    ("quota extractor reads zero percent and reset dates", testQuotaExtractorReadsZeroPercentAndResetDates),
    ("quota extractor reads supported membership plan", testQuotaExtractorReadsSupportedMembershipPlanOnly),
    ("old JSON decodes without quota", testStateSnapshotDecodesOldJSONWithoutQuota),
    ("legacy provider quota migrates", testStateSnapshotMigratesLegacyCodexProviderQuota),
    ("state JSON contains only current quota", testStateFileContainsOnlyCurrentQuotaKeys),
    ("state store rejects impossible full quota", testStateStoreRejectsImpossibleFullQuotaBeforeKnownReset),
    ("state store accepts official Codex reset", testStateStoreAcceptsOfficialCodexReset),
    ("state store preserves membership plan", testStateStoreKeepsMembershipPlanAcrossSparseQuotaUpdates),
    ("hook log line", testHookLogLineIncludesEventAndTask),
    ("hook log line includes quota summary", testHookLogLineIncludesQuotaSummary),
    ("hook bridge updates quota and project audit", testHookBridgeUpdatesQuotaAndProjectAudit),
    ("hook bridge quota-only event skips project", testHookBridgeQuotaOnlyEventDoesNotRecordProject),
    ("unified local and synced credit presentation", testUnifiedLocalAndSyncedCreditPresentation),
    ("session quota collector uses newest Codex event", testSessionQuotaCollectorUsesNewestCodexRateLimitEvent),
    ("session quota collector ignores Spark limit", testSessionQuotaCollectorIgnoresSparkRateLimitEvent),
    ("session quota collector repairs Spark contamination", testSessionQuotaCollectorRepairsNewerSparkContamination),
    ("session quota collector replaces fresh unverified cache", testSessionQuotaCollectorReplacesFreshUnverifiedCache),
    ("session quota collector accepts 5-hour-only event", testSessionQuotaCollectorAcceptsFiveHourOnlyEvent),
    ("session quota collector persists incremental cursors", testSessionQuotaCollectorPersistsOffsetsAndHandlesArchiveAndTruncation),
    ("session quota rejects future freshness", testSessionQuotaCollectorRejectsFutureObservationFreshness),
    ("app-server quota mapper reads codex limit", testAppServerQuotaMapperReadsCodexLimitByExactDurations),
    ("app-server quota mapper falls back top-level", testAppServerQuotaMapperFallsBackToTopLevelRateLimits),
    ("app-server quota mapper rejects Spark fallback", testAppServerQuotaMapperRejectsSparkFallback),
    ("app-server quota mapper clamps remaining", testAppServerQuotaMapperClampsRemainingPercent),
    ("app-server quota mapper reads reset times", testAppServerQuotaMapperReadsResetTimes),
    ("app-server quota mapper allows weekly-only window", testAppServerQuotaMapperAllowsWeeklyOnlyWindow),
    ("app-server quota mapper allows 5-hour-only window", testAppServerQuotaMapperAllowsFiveHourOnlyWindow),
    ("app-server quota mapper requires explicit supported duration", testAppServerQuotaMapperRejectsWindowsWithoutWeeklyDuration),
    ("app-server quota mapper ignores individual limit", testAppServerQuotaMapperIgnoresIndividualLimitRemainingPercent),
    ("app-server JSON-RPC line codec builds request", testAppServerJSONRPCLineCodecBuildsRequest),
    ("app-server JSON-RPC line codec decodes target response", testAppServerJSONRPCLineCodecDecodesMessagesAndFindsTargetResponse),
    ("app-server quota collector uses transport fixture", testAppServerQuotaCollectorUsesTransportFixture),
    ("app-server quota collector preserves old quota on failure", testAppServerQuotaCollectorPropagatesMissingQuotaWithoutClearingStore),
    ("app-server quota errors describe specific timeouts", testAppServerQuotaErrorsDescribeSpecificTimeouts),
    ("app-server discovers bundled ChatGPT Codex", testAppServerBinaryDiscoveryFindsBundledChatGPTCodex),
    ("quota diagnostic is sanitized", testQuotaDiagnosticContainsOnlyStatusCodeAndSource),
    ("app-server quota collector retries and succeeds", testAppServerQuotaCollectorRetriesTwiceAndSucceedsOnThirdAttempt),
    ("app-server quota collector exhausts retries", testAppServerQuotaCollectorFailsAfterThreeAttemptsAndPreservesQuota),
    ("quota refresh coordinator prevents concurrent refreshes", testQuotaRefreshCoordinatorPreventsConcurrentRefreshes),
    ("quota refresh coordinator throttles repeated logs", testQuotaRefreshCoordinatorThrottlesRepeatedFailureLogs),
    ("quota refresh countdown uses hours below one day", testQuotaRefreshCountdownUsesHoursBelowOneDay),
    ("quota display formatter uses natural date", testQuotaDisplayFormatterUsesNaturalChineseDate),
    ("updater process lock excludes concurrent checks", testUpdaterProcessLockExcludesConcurrentChecks),
    ("updater self repair handles missing unloaded and healthy jobs", testUpdaterRepairMissingAndUnloadedAndHealthy),
    ("updater self repair timer crosses MainActor safely", testUpdaterRepairTimerCreatedOnMainActorRunsInBackground),
    ("updater self repair validates loaded schedule and log paths", testUpdaterRepairChecksLoadedIntervalAndRestoresLogs),
    ("updater self repair preserves running transactions", testUpdaterRepairWrongPathAndDisabledAndBusy),
    ("updater self repair fails closed without local proof", testUpdaterRepairFailsClosedWithoutPackageOrLaunchdProof),
    ("adaptive sync and activity merge", testAdaptiveTeamSyncAndActivityMerge),
    ("team sync parses environment", testTeamSyncParsesEnvironmentFile),
    ("team device uses hardware names", testTeamDeviceUsesHardwareFamilyNames),
    ("team usage collector aggregates deltas", testTeamUsageCollectorBuildsDailySessionDelta),
    ("one-time usage backfill selects August 25 once", testOneTimeUsageBackfillSelectsOnlyAugust25AndAcknowledges),
    ("team quota report uses weekly data", testTeamQuotaReportUsesWeeklyPercentAndReset),
    ("team quota report preserves dual windows", testTeamQuotaReportPreservesDualWindowsAndPrimary),
    ("team ranking URL uses website origin", testTeamRankingURLUsesWebsiteOrigin),
    ("team ranking decodes legacy today activity", testTeamRankingDecodesLegacyTodayActivity),
    ("team ranking decodes realtime presence", testTeamRankingDecodesRealtimePresence),
    ("team ranking decodes member weekly quota", testTeamRankingDecodesMemberWeeklyQuota),
    ("team ranking decodes member 5-hour quota", testTeamRankingDecodesFiveHourQuota),
    ("team ranking distinguishes joined members", testTeamRankingDistinguishesJoinedMemberFromInvitePlaceholder),
    ("status bar highlights match website priority and workday", testStatusBarHighlightsMatchWebsitePriorityAndWorkday),
    ("avatar disk cache persists by URL", testAvatarDiskCachePersistsByRemoteURL),
    ("official Codex usage parses daily buckets", testOfficialCodexUsageParsesDailyBuckets),
    ("official usage rejects protocol errors promptly", testOfficialUsageRejectsProtocolErrorsWithoutWaitingForTimeout),
    ("official usage falls back across installed readers", testOfficialUsageFallsBackWithoutLeakingErrors),
    ("official usage accepts nullable summaries", testOfficialCodexUsageAcceptsNullableSummary),
    ("official usage derives a stable account fingerprint", testOfficialUsageDerivesStableAccountFingerprint),
    ("team payload preserves local data without official usage", testTeamPayloadPreservesLocalDataWithoutOfficialUsage),
    ("updater health cache is bounded and fresh", testUpdaterHealthCacheIsBoundedAndFresh),
    ("official usage refresh tracks UTC settlement", testOfficialUsageRefreshPolicyTracksUTCSettlement),
    ("session counter uses local filename and metadata only", testSessionCounterUsesLocalFilenameAndMetadataWithoutReadingContents),
    ("collectors reuse one session file index", testCollectorsCanReuseOneSessionFileIndexSnapshot),
    ("session activity uses acknowledged daily deltas", testSessionActivityDeltaRequiresAcknowledgementAndDailyFull),
    ("team server capability gates session deltas", testTeamServerCapabilityRequiresExactDeltaProtocol),
    ("grind history reads event timestamps only", testGrindHistoryCollectorReadsOnlyEventTimestamps),
    ("today live collector tails appended usage only", testTodayLiveCollectorStartsAtEOFAndCountsOnlyAppendedUsage),
    ("today live collector rejects split inherited spikes", testTodayLiveCollectorRejectsSplitInheritedSpikeInNewShortSession),
    ("today live collector quarantines known tails", testTodayLiveCollectorQuarantinesKnownTailAndKeepsLaterWorkMoving),
    ("today live collector validates normal breakdowns", testTodayLiveCollectorKeepsNormalDeltasAndDoesNotDoubleCountCachedInput),
    ("today live collector safely migrates v2", testTodayLiveCollectorMigratesV2WithoutResetAndClearsPendingNextDay),
    ("today live collector isolates future timestamps", testTodayLiveCollectorFutureTimestampDoesNotPoisonEarlierValidWork),
    ("today live collector baselines copied fork history", testTodayLiveCollectorBaselinesCopiedHistoryInNewFork),
    ("today live collector excludes imported usage across polls", testTodayLiveCollectorExcludesImportedTurnsAcrossPolls),
    ("compaction requests with unchanged legacy counters", testCompactionRequestCountsOnlyWithUnchangedLegacyTotal),
    ("today live collector splits local and UTC days", testTodayLiveCollectorSplitsLocalAndUTCDayAtSettlementBoundary),
    ("today live collector protects legacy UTC baseline", testTodayLiveCollectorDoesNotTrustLegacyMidDayStateAsUTCBaseline),
    ("grind history collector safely backfills thirty days", testGrindHistoryIncrementalCollectorBackfillsThirtyDaysOnce),
    ("grind history drains more than sixteen files", testGrindIncrementalDrainsMoreThanSixteenNewFiles),
    ("grind history re-reads truncated replacements", testGrindIncrementalReReadsTruncatedReplacement),
    ("grind history migrates legacy moved cursors", testGrindMigratesLegacyPathCursorAfterArchiveMove),
    ("tail collectors preserve partial rows across moves", testTailCollectorsPreservePartialRowsAcrossArchiveMove),
    ("collectors read newly archived short sessions", testCollectorsReadSessionFirstDiscoveredAfterArchiving),
    ("grind history skips oversized rows without blocking", testGrindOversizedRowDoesNotBlockNewerEvents),
    ("grind re-reads same-size atomic replacement", testGrindReReadsSameSizeAtomicReplacement),
    ("grind recovers large human input across chunks", testGrindRecoversLargeHumanInputAcrossReadChunks),
    ("grind excludes whitespace-formatted subagents", testGrindExcludesWhitespaceFormattedSubagentMetadata),
    ("grind diagnostic recovers private metadata", testGrindDiagnosticMetadataRecovery),
    ("grind diagnostic streams large files", testGrindDiagnosticStreamingLargeFiles),
    ("grind diagnostic queue retries and acknowledges", testGrindDiagnosticQueueRetry),
    ("project audit sanitizes workspace and session", testProjectActivityStoreKeepsOnlySanitizedProjectAudit),
    ("project input ledger filters and acknowledges human text", testProjectActivityBuildsReliableHumanInputOutbox),
    ("project input cursor survives archive and partial rows", testProjectInputCursorSurvivesArchiveMoveAndPartialRows),
    ("project input skips oversized rows without blocking", testProjectOversizedRowDoesNotBlockNewerInput),
    ("project audit does not invent generic purpose", testProjectActivityDoesNotInventPurposeForGenericProjectName),
    ("project audit uses neutral property purpose", testProjectActivityUsesNeutralPropertyPurpose),
    ("project input baseline is metadata-only and bounded", testProjectActivityBaselineIsMetadataOnlyAndBounded),
    ("project history backfills once for pre-backfill installs", testProjectActivityBackfillsHistoryForPreBackfillInstalls),
    ("desktop monitor installer migrates packaged monitor", testDesktopMonitorInstallerMigratesPackagedMonitor),
    ("desktop monitor replaces stale bridge request", testDesktopMonitorArchivesStaleBridgeAndPreparesCurrentRelease),
    ("main launch agent force rebootstrap", testMainAppLaunchAgentForceRebootstrapsUnchangedSignedTarget),
    ("main launch agent repairs missing jobs", testMainAppLaunchAgentRepairsMissingJobAndSurfacesBootstrapFailure),
    ("launch agent installers retry EIO safely", testLaunchAgentInstallersRetryEIOOnlyAfterConfirmedAbsence),
    ("launch agent bridge waits and refreshes both jobs", testLaunchAgentBridgeWaitsForOldUpdaterAndRefreshesBothJobs),
    ("launch agent bridge recovers missed legacy swap", testLaunchAgentBridgeRecoversBeforeSwapAndAfterLegacyRollback),
    ("launch agent bridge rolls back safely", testLaunchAgentBridgeRollsBackAndRejectsLateUnsafeCapture),
    ("launch agent bridge refuses missing rollback", testLaunchAgentBridgeRefusesMissingRollbackRelease),
    ("launch agent bridge requires older stable previous", testLaunchAgentBridgeRejectsNonOlderPreviousBeforeLaunchd),
    ("launch agent bridge preempts self-bridging updater", testLaunchAgentBridgePreemptsSelfBridgingUpdater),
    ("launch agent bridge enforces wall-clock deadline", testLaunchAgentBridgeEnforcesWallClockDeadline),
    ("launch agent bridge stops on failed takeover", testLaunchAgentBridgeStopsWhenPredecessorTakeoverFails),
    ("legacy updater takeover drains process group", testLegacyUpdaterTakeoverWaitsForWholeProcessGroup),
    ("legacy idle updater service is removed", testLegacyIdleUpdaterServiceIsRemovedBeforeRecovery),
    ("late legacy monitor repairs idle target updater", testLateLegacyMonitorRepairsOnlyIdleTargetUpdater),
    ("launch agent bridge checks updater first run", testLaunchAgentBridgeRequiresCleanFirstUpdaterRun),
    ("legacy bridge request handles pre-swap startup", testLegacyBridgeRequestPreSwapUsesActualCurrentRelease),
    ("legacy bridge request handles post-swap startup", testLegacyBridgeRequestPostSwapUsesRunningUpdaterVnodeOnly),
    ("legacy bridge includes self-bridging updater", testLegacyBridgeRequestIncludesSelfBridgingUpdater),
    ("client version comparison", testClientVersionComparison),
    ("client update signature verification", testClientUpdateVerifierAcceptsReleaseSignature),
    ("client update defaults to five minutes", testClientUpdateManifestDefaultsToFiveMinutes),
    ("client update configuration", testClientUpdateConfigurationUsesTeamServerOrigin),
    ("update ledger backs off a failing version", testUpdateLedgerBacksOffFailingVersion),
    ("client release retention cleans on launch", testClientReleaseRetentionCleansOnFirstNewAppLaunch),
    ("client release retention preserves recovery", testClientReleaseRetentionPreservesOnlyRecoveryCopy),
    ("client release retention pins bridge rollback", testClientReleaseRetentionPinsActiveBridgeRollback),
    ("bounded logs rotate", testBoundedLogRotatesBeforeExceedingLimit),
    ("bounded logs cap and serialize", testBoundedLogCapsOversizedAndSerializesConcurrentWrites),
    ("external alerts deduplicate delivered events", testExternalAlertStoreDeduplicatesDeliveredEvents),
    ("innovation bureau snapshot decodes and scopes members", testInnovationBureauSnapshotDecodesAndScopesMembers)
]

let allTests = tests + [
    ("tool membership reports scrub provider metadata", testToolMembershipUsesAllowlistedOfficialFields),
    ("antigravity primary weekly quota contract", testAntigravityPrimaryWeeklyQuotaContract),
    ("Gemini and Grok CLI usage", testGeminiAndGrokTokenCollection),
    ("Grok relaxed fallback and collectorHealth", testGrokRelaxedFallbackAndCollectorHealth),
    ("collectorHealth sanitization and thresholds", testCollectorHealthSanitizationAndThreshold),
    ("multi-tool failure counting and no failed cache", testMultiToolFailureCountingAndNoFailedCache),
    ("Grok cross-day incremental and Zouzhe additive with lock fallback", testGrokCrossDayIncrementalAndZouzheAdditiveWithLockFallback),
    ("Codex local health included in collectorHealth", testCodexLocalHealthIncludedInCollectorHealth),
    ("client update error sanitizer strips paths and credentials", testClientUpdateErrorSanitizerStripsPathsAndCredentials),
    ("mixed corrupt records count as failed and align with server allowlist", testMixedCorruptRecordsCountAsFailedAndAlignWithServerAllowlist),
    ("team roster merge tolerates case duplicates", testTeamRosterMergeToleratesCaseDuplicatesAndKeepsNewMembers),
    ("app-server credit balance reaches display", testAppServerCreditBalanceReachesDisplay),
    ("session credit collection", testSessionCreditCollection),
    ("remaining credit display", testRemainingCreditDisplay),
    ("native receipt audit canonical requests", testNativeReceiptAuditUsesCanonicalRequestsWithoutChangingCounters),
    ("native receipt audit physical copies and conflicts", testNativeReceiptAuditMergesCopiesAndRejectsConflicts),
    ("dot reconnect independent dates", testDotReconnectDatesAreIndependent),
    ("dot reconnect evidence recovery", testDotReconnectRecoveryRequiresOriginalEvidenceAndIsIdempotent),
    ("codex health cache reuses result by size and mtime", testCodexHealthCacheReusesResultBySizeAndMtime),
    ("claude streaming partial tail skipped and mixed corrupt cached", testClaudeStreamingPartialTailSkippedAndMixedCorruptCached),
    ("tool usage mixed corrupt file cached by signature", testToolUsageMixedCorruptFileCachedBySignature),
    ("update ledger caps at six hours and classifies package errors", testUpdateLedgerCapsAtSixHoursAndClassifiesPackageErrors),
    ("grind outbox does not freeze without v8 ack and allows 5m clock skew", testGrindOutboxDoesNotFreezeWithoutV8AckAndAllowsFiveMinuteClockSkew),
    ("today codex usage relaxes context window and component equation", testTodayCodexUsageRelaxesContextWindowAndComponentEquation),
    ("native usage receipt accumulates multi-step turn beyond 256", testNativeUsageReceiptAccumulatesMultiStepTurnBeyond256),
    ("cursor usage cache merges incrementally by day and tool", testCursorUsageCacheMergesIncrementallyByDayAndTool)
]
let selectedTests = ProcessInfo.processInfo.environment["WANHE_TEST_FILTER"].map { filter in allTests.filter { $0.0.contains(filter) } } ?? allTests
var failures = 0
for (name, test) in selectedTests {
    do {
        try test()
        print("PASS \(name)")
    } catch {
        failures += 1
        print("FAIL \(name): \(error)")
    }
}

if failures > 0 {
    exit(1)
}

print("All \(selectedTests.count) tests passed")
