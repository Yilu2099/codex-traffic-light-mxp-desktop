import AppKit
import SwiftUI
import CodexTrafficLightCore

@MainActor
enum StatusPopoverCapture {
    static func writePreview(to url: URL) -> Bool {
        let now = Date()
        let previewState = ProcessInfo.processInfo.environment["CODEX_LIGHT_CAPTURE_STATUS_STATE"]
        let creditPreview = previewState == "credits"
        let weeklyPreview = previewState == "weekly"
        let antigravityPreview = previewState == "antigravity" || previewState == "tools"
        let lowPreview = previewState == "low"
        let model = StatusPopoverModel()
        if antigravityPreview || lowPreview {
            model.syncedPrimaryQuotaTool = "antigravity"
            model.syncedQuota = TeamQuotaReport(
                weeklyRemainingPercent: lowPreview ? 9 : 71,
                weeklyResetsAt: now.addingTimeInterval((lowPreview ? 0.75 : 5.5) * 86_400),
                primaryWindow: .weekly,
                updatedAt: now,
                source: "antigravity",
                limitID: "antigravity"
            )
        } else {
            model.snapshot = StateSnapshot(
                updatedAt: now,
                quota: QuotaSnapshot(
                    weeklyRemainingPercent: creditPreview ? 0 : (weeklyPreview ? 91 : nil),
                    weeklyResetsAt: now.addingTimeInterval((weeklyPreview ? 6 : 4) * 86_400),
                    fiveHourRemainingPercent: creditPreview ? nil : 82,
                    fiveHourResetsAt: now.addingTimeInterval(3 * 3_600),
                    creditBalance: nil,
                    primaryWindow: creditPreview || weeklyPreview ? .weekly : .fiveHour,
                    source: "preview",
                    limitID: "codex",
                    updatedAt: now
                )
            )
            model.syncedQuota = TeamQuotaReport(
                weeklyRemainingPercent: creditPreview ? 0 : (weeklyPreview ? 91 : 48),
                weeklyResetsAt: now.addingTimeInterval((weeklyPreview ? 6 : 4) * 86_400 + 12 * 3_600),
                fiveHourRemainingPercent: creditPreview ? nil : 82,
                fiveHourResetsAt: now.addingTimeInterval(3 * 3_600),
                creditBalance: creditPreview ? 60_564 : nil,
                creditUpdatedAt: creditPreview ? now : nil,
                primaryWindow: creditPreview || weeklyPreview ? .weekly : .fiveHour,
                updatedAt: now, source: "codex-app-server", limitID: "codex"
            )
        }
        let previewRange = StatusRankingRange(
            rawValue: ProcessInfo.processInfo.environment["CODEX_LIGHT_CAPTURE_RANGE"] ?? "today"
        ) ?? .today
        let previewTokens: (zlu: Int, liguoqing: Int, qiaoyue: Int, huangning: Int, mameng: Int)
        switch previewRange {
        case .today:
            previewTokens = (583_000_000, 151_000_000, 125_000_000, 67_111_000, 38_217_000)
        case .week:
            previewTokens = (1_940_000_000, 528_000_000, 410_000_000, 255_000_000, 220_000_000)
        case .month:
            previewTokens = (6_840_000_000, 2_040_000_000, 1_350_000_000, 671_110_000, 666_760_000)
        }
        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        timeFormatter.dateFormat = "HH:mm"
        let recentActive = timeFormatter.string(from: now.addingTimeInterval(-5 * 60))
        let rankingJSON: String
        if previewState == "unjoined" {
            rankingJSON = """
            {"updatedAt":"2026-08-21 13:36","members":[
              {"id":"zlu","name":"张璐","avatar":"/avatars/58.png","tokens":1210000000,"sessions":12,"lastActive":"\(recentActive)","online":true,"grindDay":"2026-08-22","dayGrindTime":"09:42","nightGrindTime":"02:04","officialUsage":{"dataThrough":"2026-08-20"},"tokenSource":"today_live","todayLiveUpdatedAt":"2026-08-22T03:49:00Z","weeklyQuota":{"weeklyRemainingPercent":61,"weeklyUsedPercent":39,"weeklyResetsAt":"2026-08-26T03:33:00.000Z","updatedAt":"2026-08-22T03:49:00.000Z"}},
              {"id":"qiubo","name":"仇博","avatar":"/avatars/193.png","tokens":0,"sessions":0,"joined":false}
            ]}
            """
        } else {
            rankingJSON = """
            {"updatedAt":"2026-08-21 13:36","members":[
              {"id":"zlu","name":"张璐","avatar":"/avatars/58.png","tokens":\(previewTokens.zlu),"sessions":12,"streak":8,"lastActive":"\(recentActive)","online":true,"grindDay":"2026-08-22","dayGrindTime":"09:33","nightGrindTime":"02:04","officialUsage":{"dataThrough":"2026-08-20"},"tokenSource":"today_live","todayLiveUpdatedAt":"2026-08-22T03:49:00Z","membershipPlan":"pro","weeklyQuota":{"weeklyRemainingPercent":48,"weeklyUsedPercent":52,"weeklyResetsAt":"2026-08-27T03:33:00.000Z","primaryWindow":"weekly","updatedAt":"2026-08-22T03:49:00.000Z"}},
              {"id":"liguoqing","name":"李国庆","avatar":"/avatars/168.png","tokens":\(previewTokens.liguoqing),"sessions":9,"lastActive":"21:35","grindDay":"2026-08-22","dayGrindTime":"10:16","nightGrindTime":"02:03","officialUsage":{"dataThrough":"2026-08-20"},"tokenSource":"today_live","todayLiveUpdatedAt":"2026-08-22T03:10:00Z","weeklyQuota":{"weeklyRemainingPercent":17,"weeklyUsedPercent":83,"weeklyResetsAt":"2026-08-24T08:56:21.000Z","updatedAt":"2026-08-22T03:10:00.000Z"}},
              {"id":"qiaoyue","name":"乔月","avatar":"/avatars/201.png","tokens":\(previewTokens.qiaoyue),"sessions":7,"lastActive":"16:50","grindDay":"2026-08-22","dayGrindTime":"09:59","nightGrindTime":"03:08","officialUsage":{"dataThrough":"2026-08-20"},"tokenSource":"today_live","todayLiveUpdatedAt":"2026-08-22T02:35:00Z","membershipPlan":"plus","weeklyQuota":{"fiveHourRemainingPercent":82,"fiveHourUsedPercent":18,"fiveHourResetsAt":"2026-08-26T16:33:00.000Z","primaryWindow":"five_hour","updatedAt":"2026-08-22T02:35:00.000Z"}},
              {"id":"huangning","name":"黄宁","avatar":"/avatars/199.png","tokens":\(previewTokens.huangning),"sessions":5,"streak":12,"lastActive":"19:53","grindDay":"2026-08-22","dayGrindTime":"10:05","nightGrindTime":"02:11","officialUsage":{"dataThrough":"2026-08-20"},"tokenSource":"today_live","todayLiveUpdatedAt":"2026-08-22T02:10:00Z","weeklyQuota":{"weeklyRemainingPercent":58,"weeklyUsedPercent":42,"weeklyResetsAt":"2026-08-27T03:33:00.000Z","updatedAt":"2026-08-22T02:10:00.000Z"}},
              {"id":"mameng","name":"马猛","avatar":"/avatars/codex-06.png","tokens":\(previewTokens.mameng),"sessions":4,"lastActive":"20:42","grindDay":"2026-08-22","dayGrindTime":"11:02","nightGrindTime":"01:49","officialUsage":{"dataThrough":"2026-08-20"},"tokenSource":"today_live","todayLiveUpdatedAt":"2026-08-22T01:45:00Z","weeklyQuota":{"weeklyRemainingPercent":35,"weeklyUsedPercent":65,"weeklyResetsAt":"2026-08-26T03:33:00.000Z","updatedAt":"2026-08-22T01:45:00.000Z"}}
            ]}
            """
        }
        if previewState == "loading" {
            model.ranking = nil
            model.syncDetail = "正在读取团队数据…"
        } else {
            model.ranking = try? JSONDecoder().decode(TeamRankingSnapshot.self, from: Data(rankingJSON.utf8))
            if previewState != "unjoined", var today = model.ranking {
                if previewState == "tools", !today.members.isEmpty {
                    for index in today.members.indices {
                        today.members[index].name = "成员\(index + 1)"
                        let tool = index == 2 ? "gemini" : "codex"
                        today.members[index].tools = [tool]
                        today.members[index].toolTokens = [tool: today.members[index].tokens]
                    }
                    today.members[0].tools = ["codex", "antigravity", "gemini", "kimi", "grokbot"]
                    today.members[0].toolTokens = ["codex": previewTokens.zlu - 83_000_000, "antigravity": 58_000_000, "gemini": 2_000_000, "kimi": 18_000_000, "grokbot": 5_000_000]
                    let reset = ISO8601DateFormatter().string(from: now.addingTimeInterval(86400))
                    let sample = """
                    {"codex":{"remainingPercent":31,"sevenDayRemaining":31,"sevenDayResetsAt":"\(reset)"},
                     "antigravity":{"remainingPercent":71,"sevenDayRemaining":71,"sevenDayResetsAt":"\(reset)"},
                     "kimi":{"remainingPercent":52.5,"monthTotalRemaining":52.5,"monthTotalResetsAt":"\(reset)"}}
                    """
                    model.myQuotas = (try? JSONDecoder().decode([String: TeamRankingMember.ToolQuotaSummary].self, from: Data(sample.utf8))) ?? [:]
                    model.selectedQuota = ProcessInfo.processInfo.environment["CODEX_LIGHT_CAPTURE_QUOTA"]
                    today.members[0].toolQuotas = model.myQuotas
                    today.members[0].primaryQuotaTool = "antigravity"
                    today.members[0].weeklyQuota = model.syncedQuota
                    today.members[0].lastMessageAt = ISO8601DateFormatter().string(from: now.addingTimeInterval(-60))
                }
                if creditPreview, let index = today.members.firstIndex(where: { $0.id == "zlu" }) {
                    today.members[index].weeklyQuota = model.syncedQuota
                }
                if let index = today.members.firstIndex(where: { $0.id == "huangning" }) {
                    today.members[index].sessions = previewState == "streak" ? 5 : 15
                }
                if let index = today.members.firstIndex(where: { $0.id == "mameng" }) {
                    today.members[index].weeklyQuota?.weeklyRemainingPercent = 85
                }
                if previewState == "live" {
                    let formatter = ISO8601DateFormatter()
                    for index in today.members.indices {
                        today.members[index].lastMessageAt = formatter.string(from: now.addingTimeInterval(index == 0 ? -60 : -3600))
                    }
                }
                var week = today
                if let index = week.members.firstIndex(where: { $0.id == "liguoqing" }) {
                    week.members[index].tokens = 2_200_000_000
                }
                var month = today
                if let index = month.members.firstIndex(where: { $0.id == "qiaoyue" }) {
                    month.members[index].tokens = 7_000_000_000
                }
                model.ranking = today
                model.highlights = MemberHighlights.calculate(today: today, week: week, month: month, workday: "2026-08-22")
                if previewState == "long" {
                    model.highlights["liguoqing"] = MemberHighlight(kind: "quota", label: "5小时余额最足", reason: "同为5小时窗口的成员中，剩余额度比例最高")
                }
            }
            model.syncDetail = "正在同步本机数据…"
        }
        model.websiteURL = URL(string: "https://c.wanhe.cn")
        model.selectedRange = previewRange
        model.inspirationUnreadCount = Int(ProcessInfo.processInfo.environment["CODEX_LIGHT_CAPTURE_UNREAD"] ?? "0") ?? 0

        let view = NSHostingView(rootView: StatusPopoverView(
            model: model,
            openWebsite: { _ in },
            selectRange: { _ in },
            openGuide: {},
            openBureau: {},
            quit: {}
        ).environment(\.displayScale, NSScreen.main?.backingScaleFactor ?? 2))
        view.appearance = NSAppearance(named: .aqua)
        view.frame = NSRect(x: 0, y: 0, width: 456, height: 640)
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { return false }
        do {
            try png.write(to: url, options: [.atomic])
            return true
        } catch {
            return false
        }
    }
}
