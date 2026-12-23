import AppKit
import SwiftUI
import CodexTrafficLightCore

enum StatusRankingRange: String, CaseIterable, Equatable, Hashable, Sendable {
    case today
    case week
    case month

    var shortLabel: String {
        switch self {
        case .today: return "实时"
        case .week: return "周"
        case .month: return "月"
        }
    }

    var heading: String {
        switch self {
        case .today: return "今日团队活跃"
        case .week: return "本周团队活跃"
        case .month: return "本月团队活跃"
        }
    }

    var emptyUsageText: String {
        switch self {
        case .today: return "今日暂无使用"
        case .week: return "本周暂无使用"
        case .month: return "本月暂无使用"
        }
    }
}

enum DiagnosticUploadState: Equatable, Sendable {
    case idle
    case uploading
    case succeeded
    case failed
}

@MainActor
final class StatusPopoverModel: ObservableObject {
    @Published var snapshot: StateSnapshot?
    @Published var inspirationUnreadCount = 0
    @Published var ranking: TeamRankingSnapshot?
    @Published var highlights: [String: MemberHighlight] = [:]
    @Published var myQuotas: [String: TeamRankingMember.ToolQuotaSummary] = [:]
    @Published var selectedQuota: String?
    @Published var showing = false
    @Published var syncedQuota: TeamQuotaReport?
    @Published var syncedPrimaryQuotaTool: String?
    @Published var syncDetail: String = "正在读取团队数据…"
    @Published var websiteURL: URL?
    @Published var selectedRange: StatusRankingRange = .today
    @Published var isRangeLoading = false
    @Published var diagnosticUploadState: DiagnosticUploadState = .idle
}

struct StatusPopoverView: View {
    @ObservedObject var model: StatusPopoverModel
    let openWebsite: (String?) -> Void
    let selectRange: (StatusRankingRange) -> Void
    let openGuide: () -> Void
    let openBureau: () -> Void
    var reportDiagnostics: () -> Void = {}
    let quit: () -> Void

    private let canvas = Color(red: 0.985, green: 0.982, blue: 0.974)
    private let card = Color.white
    private let ink = Color(red: 0.10, green: 0.105, blue: 0.10)
    private let muted = Color(red: 0.43, green: 0.44, blue: 0.42)
    private let faint = Color(red: 0.58, green: 0.59, blue: 0.56)
    private let line = Color(red: 0.90, green: 0.90, blue: 0.87)
    private let green = Color(red: 0.25, green: 0.52, blue: 0.35)
    private let greenLight = Color(red: 0.33, green: 0.62, blue: 0.43)
    private let warn = Color(red: 0.78, green: 0.36, blue: 0.17)
    private let warnLight = Color(red: 0.90, green: 0.51, blue: 0.29)
    private let quotaWarn = Color(red: 0.851, green: 0.467, blue: 0.024)
    private let quotaDanger = Color(red: 0.863, green: 0.149, blue: 0.149)
    private let barTrack = Color(red: 0.925, green: 0.937, blue: 0.914)
    private let dayTint = Color(red: 0.985, green: 0.945, blue: 0.84)
    private let dayInk = Color(red: 0.64, green: 0.39, blue: 0.08)
    private let nightTint = Color(red: 0.90, green: 0.92, blue: 0.965)
    private let nightInk = Color(red: 0.16, green: 0.28, blue: 0.48)
    private let roster: [TeamRoster.Entry] = [
        ("zlu", "张璐", "58.png"),
        ("qiubo", "仇博", "193.png"),
        ("yangang", "杨昂", "101.png"),
        ("yangke", "杨珂", "codex-01.png"),
        ("liguoqing", "李国庆", "168.png"),
        ("mameng", "马猛", "codex-06.png"),
        ("zhanghaiqiang", "张海强", "codex-07.png"),
        ("huangning", "黄宁", "199.png"),
        ("qiaoyue", "乔月", "201.png"),
        ("lyf", "李阳峰", "169.png")
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    rankingSection
                    versionNote
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 12)
            }
            footer
        }
        .frame(width: 456, height: 640)
        .background(canvas)
        .preferredColorScheme(.light)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Group {
                    if let logo = Self.brandLogo {
                        Image(nsImage: logo)
                            .resizable()
                            .scaledToFit()
                    } else {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(green)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(green.opacity(0.13))
                    }
                }
                .frame(width: 22, height: 22)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(green.opacity(0.12), lineWidth: 0.75))

                Text("万合创新局")
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                    .foregroundStyle(ink)
                Spacer(minLength: 8)
                Text("用 AI 手搓世界")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(faint)
                    .lineLimit(1)
            }

            primaryQuotaSummary
        }
        .padding(.horizontal, 20)
        .padding(.top, 13)
        .padding(.bottom, 15)
        .background(card)
        .overlay(alignment: .bottom) { line.frame(height: 1) }
    }

    @State private var quotaHovered = false

    private struct HeaderBalance {
        let tool: String
        let period: String
        let remaining: Double?
        let reset: Date?
        var credits: String? = nil
    }

    private var primaryQuotaSummary: some View {
        let primary = model.syncedPrimaryQuotaTool ?? model.syncedQuota?.limitID ?? "codex"
        let now = Date()
        let names = ["codex": "Codex", "antigravity": "Gemini", "claude": "Claude", "kimi": "Kimi", "grok": "Grok"]
        let order = [primary] + ["codex", "antigravity", "kimi", "grok", "claude"].filter { $0 != primary }
        let cards = order.compactMap { tool -> HeaderBalance? in
            if tool == "codex", primary == tool,
               let credits = QuotaCreditPresentation.text(local: model.snapshot?.quota, synced: model.syncedQuota) {
                return HeaderBalance(tool: tool, period: "剩余积分", remaining: nil,
                    reset: model.syncedQuota?.weeklyResetsAtDate ?? model.snapshot?.quota?.weeklyResetsAt, credits: credits)
            }
            if let q = model.myQuotas[tool] {
                guard let balance = q.balances(now: now).first else { return nil }
                return HeaderBalance(tool: tool, period: balance.label, remaining: balance.percent, reset: balance.reset)
            }
            guard tool == primary else { return nil }
            let valid = quotaWindows.filter { ($0.resetsAt ?? .distantFuture) > now }
            guard let w = valid.first(where: { $0.kind == .weekly }) ?? valid.first else { return nil }
            return HeaderBalance(tool: tool, period: w.kind.label + "额度", remaining: Double(w.remainingPercent), reset: w.resetsAt)
        }
        let current = cards.first { $0.tool == model.selectedQuota } ?? cards.first
            ?? HeaderBalance(tool: primary, period: "周额度", remaining: nil, reset: nil)
        let reset = current.reset
        let credits = current.credits
        let isLow = (current.remaining ?? 100) <= 10
        let title = (names[current.tool] ?? current.tool) + " · " + current.period
        let tools = cards.map { $0.tool }
        let paused = quotaHovered || !model.showing || tools.count < 2
        let advance = {
            if let index = tools.firstIndex(of: current.tool), tools.count > 1 {
                model.selectedQuota = tools[(index + 1) % tools.count]
            }
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        ToolBrandIcon(tool: current.tool, diameter: 15)
                        Text(title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(muted)
                        if cards.count > 1 {
                            HStack(spacing: 3) {
                                ForEach(tools, id: \.self) { tool in
                                    Circle().fill(tool == current.tool ? green : barTrack).frame(width: 5, height: 5)
                                }
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(perform: advance)
                    .accessibilityAction { advance() }
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(credits ?? current.remaining.map { formatPct($0) + "%" } ?? "—")
                            .font(.system(size: 31, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(isLow ? warn : ink)
                        if credits != nil {
                            Text("积分")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(muted)
                        } else if current.remaining != nil {
                            Text(isLow ? "偏低" : "剩余")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isLow ? warn : muted)
                        }
                    }
                }

                Spacer(minLength: 0)

                VStack(alignment: .trailing, spacing: 3) {
                    if let reset {
                        Text(QuotaDisplayFormatter.refreshCountdownText(until: reset))
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(ink)
                        Text(QuotaDisplayFormatter.weeklyResetText(reset))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(isLow ? warn : green)
                            .help(QuotaDisplayFormatter.absoluteDateTimeText(reset, timeZone: TimeZone(secondsFromGMT: 8 * 3_600)!))
                    } else if current.remaining == nil, credits == nil {
                        Text("等待同步")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(muted)
                    }
                }
                .padding(.bottom, 2)
            }
            .lineLimit(1)

            if let percent = current.remaining {
                primaryQuotaBar(remainingPercent: Int(percent.rounded()), isLow: isLow)
            }
        }
        .contentShape(Rectangle())
        .onHover { quotaHovered = $0 }
        .onChange(of: model.showing) { if !$0 { quotaHovered = false } }
        .task(id: paused ? [] : [current.tool] + tools) {
            guard !paused else { return }
            do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
            guard !Task.isCancelled, model.showing, !quotaHovered else { return }
            advance()
        }
    }

    private func primaryQuotaBar(remainingPercent: Int, isLow: Bool) -> some View {
        let fraction = max(0, min(1, Double(remainingPercent) / 100))
        let fillColors = isLow ? [warn, warnLight] : [green, greenLight]
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(barTrack)
                if fraction > 0 {
                    Capsule()
                        .fill(LinearGradient(colors: fillColors, startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(6, proxy.size.width * fraction))
                }
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    private var rankingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.selectedRange.heading)
                    .font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(ink)
                Spacer()
                rangeSwitch
            }

            VStack(spacing: 0) {
                rankingRows
            }
            .background(card, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(line, lineWidth: 1))
        }
    }

    private var rangeSwitch: some View {
        HStack(spacing: 2) {
            ForEach(StatusRankingRange.allCases, id: \.rawValue) { range in
                Button {
                    guard range != model.selectedRange else { return }
                    selectRange(range)
                } label: {
                    Text(range.shortLabel)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(range == model.selectedRange ? green : muted)
                        .padding(.horizontal, range == .today ? 9 : 8)
                        .padding(.vertical, 4)
                        .background(
                            range == model.selectedRange ? green.opacity(0.09) : Color.clear,
                            in: Capsule()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("切换到\(range.heading)")
                .accessibilityAddTraits(range == model.selectedRange ? .isSelected : [])
            }
        }
        .padding(2)
        .background(line.opacity(0.42), in: Capsule())
        .opacity(model.isRangeLoading ? 0.72 : 1)
        .animation(.easeOut(duration: 0.16), value: model.selectedRange)
    }

    @ViewBuilder
    private var rankingRows: some View {
        let members = rankedMembers
        if model.ranking == nil || members.isEmpty {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(model.syncDetail)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(muted)
                Spacer()
            }
            .padding(18)
        } else {
            ForEach(Array(members.enumerated()), id: \.element.id) { index, member in
                memberRow(member)
                if index < members.count - 1 {
                    line.frame(height: 1)
                }
            }
        }
    }

    private func memberRow(_ member: TeamRankingMember) -> some View {
        Button { openWebsite(member.id) } label: {
            HStack(alignment: .center, spacing: 10) {
                avatar(member)
                if member.hasEverJoined {
                    joinedMemberDetails(member)
                } else {
                    HStack(spacing: 10) {
                        Text(displayName(member))
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(ink)
                            .lineLimit(1)
                        Text("众神未归位")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(muted)
                            .lineLimit(1)
                        Spacer()
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func joinedMemberDetails(_ member: TeamRankingMember) -> some View {
        let online = member.online == true
        let groups = member.badgeToolGroups
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(displayName(member))
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                if !groups.isEmpty {
                    HStack(spacing: 0) {
                        ForEach(groups, id: \.self) { tools in
                            StatusToolBadge(
                                tools: tools,
                                tokens: member.toolTokens,
                                quotas: member.toolQuotas,
                                periodLabel: model.selectedRange.badgePeriodLabel
                            )
                        }
                    }
                    .fixedSize()
                }
                onlineStatusDot(
                    isOnline: online,
                    hasActivity: online || member.tokens > 0 || member.sessions > 0
                )
                Text(memberActiveText(member))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 1) {
                    Text(formatTokens(member.tokens))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(ink)
                    Text("Token")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(muted)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            memberQuotaProgress(member)
            grindActivityBand(member)
        }
        .frame(maxWidth: .infinity)
    }

    private func onlineStatusDot(isOnline: Bool, hasActivity: Bool) -> some View {
        ZStack {
            Circle()
                .fill(hasActivity ? green : muted.opacity(0.45))
                .frame(width: 7, height: 7)
                .shadow(color: isOnline ? green.opacity(0.72) : .clear, radius: 3.2)
        }
        .frame(width: 8, height: 8)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func avatar(_ member: TeamRankingMember) -> some View {
        VStack(spacing: -6) {
            ZStack {
                Circle().fill(green.opacity(0.11))
                if let image = localAvatar(member) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else if let url = avatarURL(member) {
                    PersistentAvatarImage(url: url, fallbackText: String(displayName(member).prefix(1)))
                        .id(url.absoluteString)
                        .foregroundStyle(ink)
                } else {
                    Text(String(displayName(member).prefix(1)))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(ink)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(Circle())

            if let highlight = model.highlights[member.id] {
                let colors = highlightColors(highlight.kind)
                Text(highlight.label)
                    .font(.system(size: 8, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(colors.ink)
                    .padding(.horizontal, 4)
                    .frame(maxWidth: 62, minHeight: 17)
                    .background(colors.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(colors.border, lineWidth: 1))
                    .help(highlight.reason)
            }
        }
        .frame(width: 62)
    }

    private func highlightColors(_ kind: String) -> (ink: Color, fill: Color, border: Color) {
        switch kind {
        case "lead": return (Color(red: 0.61, green: 0.29, blue: 0.11), Color(red: 1, green: 0.87, blue: 0.73), Color(red: 0.90, green: 0.68, blue: 0.49))
        case "quota": return (Color(red: 0.25, green: 0.44, blue: 0.30), Color(red: 0.88, green: 0.94, blue: 0.85), Color(red: 0.66, green: 0.77, blue: 0.60))
        case "late": return (Color(red: 0.38, green: 0.40, blue: 0.55), Color(red: 0.91, green: 0.90, blue: 0.96), Color(red: 0.73, green: 0.72, blue: 0.84))
        default: return (Color(red: 0.47, green: 0.32, blue: 0.10), Color(red: 1, green: 0.91, blue: 0.63), Color(red: 0.86, green: 0.73, blue: 0.38))
        }
    }

    private var versionNote: some View {
        HStack(spacing: 9) {
            Text("已更新 \(ClientVersion.current.split(separator: ".").last ?? "0") 次")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(muted.opacity(0.78))
                .fixedSize()
            Circle()
                .fill(line)
                .frame(width: 3, height: 3)
            Button(action: openGuide) {
                Label("使用说明", systemImage: "book.closed")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(green)
            }
            .buttonStyle(.plain)
            .disabled(model.websiteURL == nil)
            Circle()
                .fill(line)
                .frame(width: 3, height: 3)
            Button(action: reportDiagnostics) {
                diagnosticButtonLabel
            }
            .buttonStyle(.plain)
            .disabled(model.websiteURL == nil || model.diagnosticUploadState == .uploading)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var diagnosticButtonLabel: some View {
        switch model.diagnosticUploadState {
        case .idle:
            Label("一键上报诊断", systemImage: "stethoscope")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(green)
        case .uploading:
            Label("正在上报…", systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(muted)
        case .succeeded:
            Label("已上报成功", systemImage: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(green)
        case .failed:
            Label("上报失败", systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(warn)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button { openWebsite(nil) } label: {
                footerLabel("排行榜网站", icon: "safari")
            }
            .disabled(model.websiteURL == nil)

            Link(destination: shareURL("inspiration")) {
                footerLabel("手搓分享", icon: "lightbulb")
            }
            .disabled(model.websiteURL == nil)
            .overlay(alignment: .topTrailing) {
                if model.inspirationUnreadCount > 0 {
                    Text(model.inspirationUnreadCount > 99 ? "99+" : "\(model.inspirationUnreadCount)")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Color(red: 1, green: 0.23, blue: 0.19), in: Circle())
                        .offset(x: 5, y: -7)
                        .accessibilityLabel("\(model.inspirationUnreadCount) 篇未查看手搓分享")
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(card)
        .overlay(alignment: .top) { line.frame(height: 1) }
    }

    private func shareURL(_ path: String) -> URL {
        (model.websiteURL ?? URL(string: "https://c.wanhe.cn")!).appendingPathComponent(path)
    }

    private func footerLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.system(size: 12, weight: .bold))
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .foregroundStyle(green)
            .background(green.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(green.opacity(0.14), lineWidth: 1)
            }
    }

    private var rankedMembers: [TeamRankingMember] {
        TeamRoster.merge(model.ranking?.members ?? [], roster: roster)
    }

    private func displayName(_ member: TeamRankingMember) -> String {
        let serverName = member.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !serverName.isEmpty { return serverName }
        return TeamRoster.entry(for: member.id, in: roster)?.name ?? member.id
    }

    private func memberActiveText(_ member: TeamRankingMember) -> String {
        if member.tokens <= 0 && member.sessions <= 0 {
            return member.hasEverJoined ? model.selectedRange.emptyUsageText : "还未加入"
        }
        if let lastActive = validLastActive(member) {
            return member.online == true ? "开搓中" : "最后 \(lastActive)"
        }
        return officialDate(member)
    }

    private func validLastActive(_ member: TeamRankingMember) -> String? {
        guard let lastActive = member.lastActive, !lastActive.isEmpty, lastActive != "-" else { return nil }
        return lastActive
    }

    private func memberQuotaProgress(_ member: TeamRankingMember) -> some View {
        HStack(spacing: 7) {
            if let quota = member.weeklyQuota?.preferredWindow {
                let credits = QuotaCreditPresentation.text(local: nil, synced: member.weeklyQuota)
                let prefix = TeamQuotaReport.shortSourcePrefix(
                    for: member.weeklyQuota?.limitID,
                    primaryQuotaTool: member.primaryQuotaTool
                )
                Text(credits.map { "\(prefix)剩余额度 \($0)" } ?? "\(prefix)\(quota.kind.label)余额 \(quota.remainingPercent)%")
                    .font(.system(size: 9.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(green)
                    .fixedSize(horizontal: true, vertical: false)
                if credits == nil {
                    memberQuotaBar(remainingPercent: quota.remainingPercent)
                }
                Text(memberQuotaResetText(credits != nil ? member.weeklyQuota?.weeklyResetsAtDate : quota.resetsAt))
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Text("额度待同步 · 刷新待更新")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(muted)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func memberQuotaBar(remainingPercent: Int) -> some View {
        let clamped = max(0, min(100, remainingPercent))
        let fraction = Double(clamped) / 100
        let barColor: Color = clamped <= 5 ? quotaDanger : (clamped <= 20 ? quotaWarn : green)
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(barTrack)
                if fraction > 0 {
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(4, proxy.size.width * fraction))
                }
            }
        }
        .frame(width: 64, height: 5.5)
        .accessibilityHidden(true)
    }

    private func grindActivityBand(_ member: TeamRankingMember) -> some View {
        ZStack {
            GeometryReader { proxy in
                let width = proxy.size.width
                let height = proxy.size.height
                let middle = width / 2
                let slant: CGFloat = 7
                let seam: CGFloat = 1.25

                Path { path in
                    path.move(to: .zero)
                    path.addLine(to: CGPoint(x: middle + slant - seam, y: 0))
                    path.addLine(to: CGPoint(x: middle - slant - seam, y: height))
                    path.addLine(to: CGPoint(x: 0, y: height))
                    path.closeSubpath()
                }
                .fill(dayTint)

                Path { path in
                    path.move(to: CGPoint(x: middle + slant + seam, y: 0))
                    path.addLine(to: CGPoint(x: width, y: 0))
                    path.addLine(to: CGPoint(x: width, y: height))
                    path.addLine(to: CGPoint(x: middle - slant + seam, y: height))
                    path.closeSubpath()
                }
                .fill(nightTint)
            }

            HStack(spacing: 0) {
                grindBandSegment(
                    icon: "sun.max.fill",
                    text: GrindDisplayFormatter.start(member.dayGrindTime),
                    foreground: dayInk
                )
                grindBandSegment(
                    icon: "moon.fill",
                    text: GrindDisplayFormatter.status(lastMessageAt: member.lastMessageAt, previousFinish: member.nightGrindTime),
                    foreground: nightInk
                )
            }
        }
        .frame(maxWidth: .infinity, minHeight: 25)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(line.opacity(0.55), lineWidth: 0.5))
    }

    private func grindBandSegment(icon: String, text: String, foreground: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
            Text(text)
                .font(.system(size: 9.5, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(foreground)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 3.5)
    }

    private func memberQuotaResetText(_ date: Date?) -> String {
        guard let date else { return "刷新时间待更新" }
        return QuotaDisplayFormatter.refreshCountdownText(until: date)
    }

    private func localAvatar(_ member: TeamRankingMember) -> NSImage? {
        let serverFilename = member.avatar?.split(separator: "/").last.map(String.init)
        guard let filename = serverFilename ?? TeamRoster.entry(for: member.id, in: roster)?.avatar else { return nil }
        return BundledAvatarStore.image(for: filename)
    }

    // Ranking refreshes redraw the view, so decode this local asset once per process.
    private static let brandLogo: NSImage? = {
        let url = Bundle.module.url(forResource: "wanhe-app-icon-96", withExtension: "png", subdirectory: "Brand")
            ?? Bundle.module.url(forResource: "wanhe-app-icon-96", withExtension: "png")
        return url.flatMap(NSImage.init(contentsOf:))
    }()

    private var quotaWindows: [CodexQuotaWindow] {
        if let quota = model.syncedQuota {
            return quota.availableWindows
        }
        guard (model.syncedPrimaryQuotaTool ?? "codex") == "codex" else { return [] }
        guard let quota = model.snapshot?.quota,
              quota.limitID == CodexSessionQuotaCollector.primaryLimitID else { return [] }
        return quota.availableWindows
    }

    private var syncStatus: String {
        if model.ranking != nil { return model.syncDetail.isEmpty ? "已连接" : model.syncDetail }
        return "同步中"
    }

    private func officialDate(_ member: TeamRankingMember) -> String {
        if let day = member.officialUsage?.dataThrough {
            return "官方至 " + day.dropFirst(5).replacingOccurrences(of: "-", with: "/")
        }
        if let lastActive = member.lastActive, !lastActive.isEmpty, lastActive != "-" {
            return "更新至 \(lastActive)"
        }
        return member.tokens > 0 ? "今日已统计" : "今日暂无使用"
    }

    private func avatarURL(_ member: TeamRankingMember) -> URL? {
        guard var base = model.websiteURL else { return nil }
        if let path = member.avatar, path.hasPrefix("/") {
            base.append(path: String(path.dropFirst()))
            return base
        }
        let value = member.id.unicodeScalars.reduce(0) { (($0 << 5) - $0 + Int($1.value)) & 0x7fffffff }
        base.append(path: "avatars/codex-\(String(format: "%02d", value % 16 + 1)).png")
        return base
    }

    private func formatTokens(_ value: Int) -> String {
        if value >= 100_000_000 {
            return String(format: "%.2f亿", (Double(value) / 1_000_000).rounded() / 100)
        }
        if value >= 10_000 { return String(format: "%.2f万", (Double(value) / 100).rounded() / 100) }
        return NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
    }
}

private extension StatusRankingRange {
    var badgePeriodLabel: String {
        switch self {
        case .today: return "今日"
        case .week: return "本周"
        case .month: return "本月"
        }
    }
}

private struct ToolBrandIcon: View {
    private let brand: String
    let diameter: CGFloat

    init(tool: String, diameter: CGFloat) {
        // Only share the artwork. The callers keep separate usage and quota keys.
        switch tool {
        case "gemini": brand = "antigravity"
        case "grokbot": brand = "grok"
        default: brand = tool
        }
        self.diameter = diameter
    }

    private static let images: [String: NSImage] = {
        let names = ["codex", "antigravity", "claude", "grok", "kimi", "deepseek", "zhipu", "qwen", "cursor"]
        var images: [String: NSImage] = [:]
        for name in names {
            let resource = "tool-" + name
            let ext = name == "codex" ? "svg" : "png"
            let url = Bundle.module.url(forResource: resource, withExtension: ext, subdirectory: "Brand")
                ?? Bundle.module.url(forResource: resource, withExtension: ext)
            images[name] = url.flatMap(NSImage.init(contentsOf:))
        }
        return images
    }()

    // The glyphs have different built-in margins. Keep the round artwork edge to edge.
    private var scale: CGFloat {
        switch brand {
        case "codex": return 0.96
        case "antigravity": return 0.84
        case "claude": return 0.90
        case "deepseek": return 0.94
        default: return 1
        }
    }

    var body: some View {
        ZStack {
            Color.white
            if let image = Self.images[brand] {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: diameter * scale, height: diameter * scale)
                    // Raise the arch so both lower tips fit inside the circle.
                    .offset(y: brand == "antigravity" ? -diameter * 0.10 : 0)
            } else {
                Text(String(brand.prefix(1)).uppercased())
                    .font(.system(size: diameter * 0.6, weight: .bold, design: .rounded))
                    .foregroundStyle(brand == "muse" ? Color(red: 0.49, green: 0.23, blue: 0.93) : Color.black.opacity(0.75))
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
        .accessibilityHidden(true)
    }
}

private struct StatusToolBadge: View {
    let tools: [String]
    let tokens: [String: Int]?
    let quotas: [String: TeamRankingMember.ToolQuotaSummary]?
    let periodLabel: String

    @State private var isHovered = false
    @State private var isPinned = false

    private var showPopover: Binding<Bool> {
        Binding(
            get: { isHovered || isPinned },
            set: { if !$0 { isHovered = false; isPinned = false } }
        )
    }

    private func displayName(_ tool: String) -> String {
        ["codex": "Codex", "claude": "Claude", "antigravity": "Antigravity", "muse": "Muse Code",
         "kimi": "Kimi", "gemini": "Gemini CLI", "grok": "Grok", "grokbot": "Grok Bot",
         "opencode": "OpenCode", "qwen": "千问", "cursor": "Cursor", "pi": "Pi",
         "deepseek": "DeepSeek", "zhipu": "智谱 GLM"][tool] ?? tool
    }

    var body: some View {
        Button {
            isPinned.toggle()
        } label: {
            if let tool = tools.first {
                ToolBrandIcon(tool: tool, diameter: 13)
                    .shadow(color: Color.black.opacity(0.05), radius: 1, x: 0, y: 0.5)
                    .frame(width: 21, height: 21)
                    .contentShape(Circle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tools.map(displayName).joined(separator: "、"))
        .onHover { hovering in
            isHovered = hovering
        }
        .popover(isPresented: showPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(tools, id: \.self) { tool in
                    if tool != tools.first { Divider() }
                    toolDetails(tool)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minWidth: 162)
            .fixedSize()
        }
    }

    @ViewBuilder
    private func toolDetails(_ tool: String) -> some View {
        let balances = quotas?[tool]?.balances() ?? []
        HStack(spacing: 12) {
            Text(displayName(tool))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary)
            Spacer(minLength: 8)
        }
        if let count = tokens?[tool], count > 0 {
            popoverRow("\(periodLabel)用量", formatBadgeTokens(count))
        } else if tool == "codex" || tools.count > 1 {
            popoverRow("\(periodLabel)用量", "待同步")
        }
        ForEach(balances, id: \.label) { balance in
            popoverRow(balance.label + "剩余", formatPct(balance.percent) + "%")
            if let reset = balance.reset {
                popoverRow("刷新时间", QuotaDisplayFormatter.weeklyResetText(reset))
            }
        }
    }

    private func popoverRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(Color.primary)
        }
    }

    private func formatBadgeTokens(_ value: Int) -> String {
        if value >= 100_000_000 {
            return String(format: "%.2f 亿", (Double(value) / 1_000_000).rounded() / 100)
        }
        if value >= 10_000 {
            return String(format: "%.2f 万", (Double(value) / 100).rounded() / 100)
        }
        return NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
    }
}

private func formatPct(_ value: Double) -> String {
    let rounded = (value * 10).rounded() / 10
    return rounded.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(rounded)) : String(format: "%.1f", rounded)
}
