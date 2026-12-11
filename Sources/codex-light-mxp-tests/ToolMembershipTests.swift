import Foundation
import CodexTrafficLightCore

func testToolMembershipUsesAllowlistedOfficialFields() throws {
    let now = ISO8601DateFormatter().date(from: "2026-11-18T10:30:00Z")!
    let claude = Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"MAX","email":"private@example.invalid","orgId":"private-org"}"#.utf8)
    let claudeReport = ToolMembershipSource.claudeAccount(claude, now: now)
    try expectEqual(claudeReport?.plan, "max", "known subscription plan")
    try expect(claudeReport?.windows == nil, "statusline windows do not identify the account")
    let api = Data(#"{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty","subscriptionType":"max"}"#.utf8)
    try expect(ToolMembershipSource.claudeAccount(api, now: now) == nil, "API keys do not prove a subscription")

    let profile = Data(#"{"code":0,"data":{"kind":"ok","userInfo":{"userLevelName":"Pro","userId":42,"email":"private@example.invalid"}}}"#.utf8)
    let usage = Data(#"{"code":0,"data":{"kind":"ok","quota":{"usages":{"limit5h":{"usedRatio":0},"limit7d":{"usedRatio":true},"monthTotal":{"usedRatio":0.42,"resetAt":"2026-11-22T10:30:00.125Z"},"monthCode":{"usedRatio":1.3}},"extraUsage":{"balanceCents":500}}}}"#.utf8)
    let report = ToolMembershipSource.kimi(usage: usage, profile: profile, now: now)
    try expectEqual(report?.plan, "pro", "returned plan name")
    try expectEqual(report?.windows?.map(\.key), ["five_hour", "month_total"], "accept only present, valid quota windows")
    try expectEqual(report?.windows?.map(\.usedPercent), [0, 42], "ratios become percentages without counting Tokens")
    let uploaded = String(decoding: try JSONEncoder().encode(["claude": claudeReport, "kimi": report]), as: UTF8.self)
    try expect(!uploaded.contains("@") && !uploaded.contains("balance") && !uploaded.contains("private"), "source account data stays on-device")

    let failed = Data(#"{"code":0,"data":{"kind":"error","message":"member unavailable"}}"#.utf8)
    let unknown = Data(#"{"code":0,"data":{"kind":"ok","userInfo":{"userLevelName":"private@example.invalid"}}}"#.utf8)
    try expect(ToolMembershipSource.kimi(usage: failed, profile: unknown, now: now) == nil, "unknown values never become a plan or a zero window")
}

func testAntigravityPrimaryWeeklyQuotaContract() throws {
    let payload = """
    {
      "updatedAt": "2026-12-06T16:36:00.000Z",
      "members": [
        {
          "id": "zlu",
          "name": "张璐",
          "tokens": 120000,
          "sessions": 3,
          "primaryQuotaTool": "antigravity",
          "weeklyQuota": {
            "fiveHourRemainingPercent": 88,
            "fiveHourUsedPercent": 12,
            "fiveHourResetsAt": "2026-12-06T18:00:36.000Z",
            "weeklyRemainingPercent": 84,
            "weeklyUsedPercent": 16,
            "weeklyResetsAt": "2026-12-12T22:00:36.000Z",
            "primaryWindow": "weekly",
            "updatedAt": "2026-12-06T16:35:45.000Z",
            "source": "antigravity",
            "limitId": "antigravity"
          }
        }
      ]
    }
    """
    let snapshot = try JSONDecoder().decode(TeamRankingSnapshot.self, from: Data(payload.utf8))
    let quota = snapshot.quota(for: "zlu")
    try expectEqual(snapshot.primaryQuotaTool(for: "zlu"), "antigravity", "primaryQuotaTool should decode")
    try expectEqual(quota?.isAntigravity, true, "antigravity limitId should be recognized")
    try expectEqual(quota?.weeklyCardTitle, "Gemini 周额度", "antigravity card title should be concise Gemini")
    try expectEqual(quota?.shortSourcePrefix, "Gemini ", "row prefix should be concise Gemini with trailing space")
    try expectEqual(quota?.preferredWindow?.kind, .weekly, "weekly window should be primary")
    try expectEqual(quota?.preferredWindow?.remainingPercent, 84, "weekly percentage should decode as Int")

    let now = ISO8601DateFormatter().date(from: "2026-12-06T16:36:00Z")!
    let reset = ISO8601DateFormatter().date(from: "2026-12-12T22:00:36Z")!
    let localCodexCredit = QuotaSnapshot(
        weeklyRemainingPercent: 0,
        weeklyResetsAt: reset,
        creditBalance: 5000,
        source: "codex-app-server",
        limitID: "codex",
        updatedAt: now
    )
    let zeroAntigravity = TeamQuotaReport(
        weeklyRemainingPercent: 0,
        weeklyResetsAt: reset,
        primaryWindow: .weekly,
        updatedAt: now,
        source: "antigravity",
        limitID: "antigravity"
    )
    try expectEqual(
        QuotaCreditPresentation.text(local: localCodexCredit, synced: zeroAntigravity, now: now),
        nil,
        "local Codex credit balance must never bleed into Antigravity weekly quota"
    )

    try expectEqual(TeamQuotaReport.shortSourcePrefix(for: "antigravity"), "Gemini ", "antigravity prefix")
    try expectEqual(TeamQuotaReport.shortSourcePrefix(for: "claude"), "Claude ", "claude prefix")
    try expectEqual(TeamQuotaReport.shortSourcePrefix(for: "kimi"), "Kimi ", "kimi prefix")
    try expectEqual(TeamQuotaReport.shortSourcePrefix(for: "grok"), "Grok ", "grok prefix")
    try expectEqual(TeamQuotaReport.shortSourcePrefix(for: "codex"), "Codex ", "codex prefix should be explicit")
    try expectEqual(TeamQuotaReport.shortSourcePrefix(for: nil, primaryQuotaTool: "antigravity"), "Gemini ", "fallback to primaryQuotaTool")
    try expectEqual(TeamQuotaReport.shortSourcePrefix(for: nil, primaryQuotaTool: "auto"), "", "auto primaryQuotaTool has no prefix")
    try expectEqual(TeamQuotaReport.weeklyCardTitle(for: "antigravity"), "Gemini 周额度", "antigravity card title")
    try expectEqual(TeamQuotaReport.weeklyCardTitle(for: "claude"), "Claude 周额度", "claude card title")
    try expectEqual(TeamQuotaReport.weeklyCardTitle(for: "kimi"), "Kimi 周额度", "kimi card title")
    try expectEqual(TeamQuotaReport.weeklyCardTitle(for: "grok"), "Grok 周额度", "grok card title")
    try expectEqual(TeamQuotaReport.weeklyCardTitle(for: "codex"), "Codex 周额度", "codex card title")
}
