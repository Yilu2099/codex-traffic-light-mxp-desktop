import CryptoKit
import Darwin
import Foundation

public enum TeamUsageSyncError: Error, CustomStringConvertible {
    case invalidConfiguration(String)
    case invalidEndpoint
    case serverRejected(status: Int, message: String)
    case invalidResponse

    public var description: String {
        switch self {
        case .invalidConfiguration(let field):
            return "Team sync configuration is missing \(field)"
        case .invalidEndpoint:
            return "Team sync endpoint is invalid"
        case .serverRejected(let status, let message):
            return "Team sync server rejected the upload (\(status)): \(message)"
        case .invalidResponse:
            return "Team sync server returned an invalid response"
        }
    }
}

public struct TeamSyncConfiguration: Equatable, Sendable {
    public var endpoint: URL
    public var token: String
    public var userID: String
    public var userName: String
    public var team: String
    public var role: String
    public var codexHome: URL
    public var collectDays: Int

    public init(
        endpoint: URL,
        token: String,
        userID: String,
        userName: String,
        team: String,
        role: String,
        codexHome: URL,
        collectDays: Int = 45
    ) {
        self.endpoint = endpoint
        self.token = token
        self.userID = userID
        self.userName = userName
        self.team = team
        self.role = role
        self.codexHome = codexHome
        self.collectDays = max(1, min(365, collectDays))
    }

    public static func defaultConfigURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wanhe-codex-token/config.env")
    }

    public static func load(from url: URL = defaultConfigURL()) -> TeamSyncConfiguration? {
        guard let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let values = parseEnvironmentFile(source)
        guard let endpointText = values["WANHE_ENDPOINT"],
              let endpoint = URL(string: endpointText),
              !endpointText.isEmpty,
              let token = values["WANHE_INGEST_TOKEN"], !token.isEmpty,
              let userID = values["WANHE_USER_ID"], !userID.isEmpty,
              let userName = values["WANHE_USER_NAME"], !userName.isEmpty else {
            return nil
        }
        let home = values["CODEX_HOME"].map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
        return TeamSyncConfiguration(
            endpoint: endpoint,
            token: token,
            userID: userID,
            userName: userName,
            team: values["WANHE_TEAM"] ?? "万合创新局",
            role: values["WANHE_ROLE"] ?? "Codex 使用者",
            codexHome: home,
            collectDays: Int(values["WANHE_COLLECT_DAYS"] ?? "45") ?? 45
        )
    }

    public static func parseEnvironmentFile(_ source: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in source.split(whereSeparator: \String.Element.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#"), let separator = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<separator]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               let first = value.first,
               let last = value.last,
               (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                value.removeFirst()
                value.removeLast()
            }
            if !key.isEmpty { result[key] = value }
        }
        return result
    }
}

public struct TeamDeviceIdentity: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var name: String
    public var modelIdentifier: String
    public var legacyIDs: [String]

    enum CodingKeys: String, CodingKey {
        case id, kind, name
        case modelIdentifier = "modelIdentifier"
        case legacyIDs = "legacyIds"
    }

    public init(id: String, kind: String, name: String, modelIdentifier: String, legacyIDs: [String] = []) {
        self.id = id
        self.kind = kind
        self.name = name
        self.modelIdentifier = modelIdentifier
        self.legacyIDs = legacyIDs
    }

    // Model identifier, product name and IOPlatformUUID cannot change while the process is
    // alive, but current() sits on the 15-second presence path and used to re-run
    // system_profiler + ioreg every time — roughly 13,000 subprocess spawns per Mac per day,
    // burned even while offline, because it runs before the network call. Probe once instead.
    private static let cached = probe()

    public static func current() -> TeamDeviceIdentity { cached }

    private static func probe() -> TeamDeviceIdentity {
        let hardware = systemProfilerHardware()
        let modelIdentifier = hardware.modelIdentifier.isEmpty ? sysctlString("hw.model") : hardware.modelIdentifier
        let productName = hardware.productName.isEmpty ? friendlyProductName(for: modelIdentifier) : hardware.productName
        let platformUUID = ioPlatformUUID()
        let fallbackSeed = "\(modelIdentifier)|\(Host.current().localizedName ?? ProcessInfo.processInfo.hostName)"
        let deviceID = shortHash(platformUUID.isEmpty ? fallbackSeed : platformUUID)
        let legacyID = shortHash(ProcessInfo.processInfo.hostName)
        return TeamDeviceIdentity(
            id: deviceID,
            kind: "mac",
            name: productName,
            modelIdentifier: modelIdentifier,
            legacyIDs: legacyID == deviceID ? [] : [legacyID]
        )
    }

    public static func friendlyProductName(for modelIdentifier: String) -> String {
        let value = modelIdentifier.lowercased()
        if value.contains("macbookair") { return "MacBook Air" }
        if value.contains("macbookpro") { return "MacBook Pro" }
        if value.contains("macbook") { return "MacBook" }
        if value.contains("macstudio") { return "Mac Studio" }
        if value.contains("macmini") { return "Mac mini" }
        if value.contains("imac") { return "iMac" }
        if value.contains("macpro") { return "Mac Pro" }
        return "Mac"
    }

    public var displayLabel: String {
        guard !modelIdentifier.isEmpty, modelIdentifier.caseInsensitiveCompare(name) != .orderedSame else { return name }
        return "\(name) · \(modelIdentifier)"
    }

    private static func shortHash(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(12).description
    }

    private static func sysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return "" }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func run(_ executable: String, _ arguments: [String]) -> Data? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: watchdog)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            watchdog.cancel()
            guard process.terminationStatus == 0 else { return nil }
            return data
        } catch {
            return nil
        }
    }

    private static func systemProfilerHardware() -> (productName: String, modelIdentifier: String) {
        guard let data = run("/usr/sbin/system_profiler", ["SPHardwareDataType", "-json"]),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["SPHardwareDataType"] as? [[String: Any]],
              let row = rows.first else { return ("", "") }
        return (
            String(describing: row["machine_name"] ?? ""),
            String(describing: row["machine_model"] ?? "")
        )
    }

    private static func ioPlatformUUID() -> String {
        guard let data = run("/usr/sbin/ioreg", ["-rd1", "-c", "IOPlatformExpertDevice"]),
              let text = String(data: data, encoding: .utf8),
              let range = text.range(of: #"\"IOPlatformUUID\"\s*=\s*\"([^\"]+)\""#, options: .regularExpression) else {
            return ""
        }
        let match = String(text[range])
        return match.split(separator: "\"").dropFirst(3).first.map(String.init) ?? ""
    }
}

public struct TeamQuotaReport: Codable, Equatable, Sendable {
    public var fiveHourRemainingPercent: Int?
    public var fiveHourUsedPercent: Int?
    public var weeklyRemainingPercent: Int?
    public var weeklyUsedPercent: Int?
    public var fiveHourResetsAt: String?
    public var weeklyResetsAt: String?
    public var creditUpdatedAt: String?
    public var creditBalance: Double?
    public var primaryWindow: CodexQuotaWindowKind?
    public var updatedAt: String
    public var source: String?
    public var limitID: String?
    public var planType: String?

    enum CodingKeys: String, CodingKey {
        case fiveHourRemainingPercent
        case fiveHourUsedPercent
        case weeklyRemainingPercent = "weeklyRemainingPercent"
        case weeklyUsedPercent = "weeklyUsedPercent"
        case fiveHourResetsAt
        case weeklyResetsAt = "weeklyResetsAt"
        case creditUpdatedAt
        case creditBalance
        case primaryWindow
        case updatedAt
        case source
        case limitID = "limitId"
        case planType
    }

    public init(
        weeklyRemainingPercent: Int? = nil,
        weeklyResetsAt: Date? = nil,
        fiveHourRemainingPercent: Int? = nil,
        fiveHourResetsAt: Date? = nil,
        creditBalance: Double? = nil,
        creditUpdatedAt: Date? = nil,
        primaryWindow: CodexQuotaWindowKind? = nil,
        updatedAt: Date,
        source: String? = nil,
        limitID: String? = nil,
        planType: String? = nil
    ) {
        self.fiveHourRemainingPercent = fiveHourRemainingPercent.map { min(100, max(0, $0)) }
        self.fiveHourUsedPercent = self.fiveHourRemainingPercent.map { 100 - $0 }
        self.weeklyRemainingPercent = weeklyRemainingPercent.map { min(100, max(0, $0)) }
        self.weeklyUsedPercent = self.weeklyRemainingPercent.map { 100 - $0 }
        self.fiveHourResetsAt = fiveHourResetsAt.map(Self.isoString)
        self.weeklyResetsAt = weeklyResetsAt.map(Self.isoString)
        self.creditBalance = creditBalance.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.creditUpdatedAt = creditUpdatedAt.map(Self.isoString)
        self.primaryWindow = primaryWindow ?? (fiveHourRemainingPercent != nil ? .fiveHour : .weekly)
        self.updatedAt = Self.isoString(updatedAt)
        self.source = source
        self.limitID = limitID
        self.planType = MembershipPlanType.normalized(planType)
    }

    public static func from(snapshot: StateSnapshot) -> TeamQuotaReport? {
        guard let quota = snapshot.quota,
              quota.limitID == CodexSessionQuotaCollector.primaryLimitID,
              quota.preferredWindow != nil else { return nil }
        return TeamQuotaReport(
            weeklyRemainingPercent: quota.weeklyRemainingPercent,
            weeklyResetsAt: quota.weeklyResetsAt,
            fiveHourRemainingPercent: quota.fiveHourRemainingPercent,
            fiveHourResetsAt: quota.fiveHourResetsAt,
            creditBalance: quota.freshCreditBalance(),
            creditUpdatedAt: quota.freshCreditBalance() != nil ? quota.updatedAt : nil,
            primaryWindow: quota.primaryWindow,
            updatedAt: quota.updatedAt,
            source: quota.source,
            limitID: quota.limitID,
            planType: quota.planType
        )
    }

    public var availableWindows: [CodexQuotaWindow] {
        var windows: [CodexQuotaWindow] = []
        if let remaining = fiveHourRemainingPercent {
            windows.append(CodexQuotaWindow(kind: .fiveHour, remainingPercent: remaining, resetsAt: fiveHourResetsAtDate))
        }
        if let remaining = weeklyRemainingPercent {
            windows.append(CodexQuotaWindow(kind: .weekly, remainingPercent: remaining, resetsAt: weeklyResetsAtDate))
        }
        if let primaryWindow, let index = windows.firstIndex(where: { $0.kind == primaryWindow }), index > 0 {
            windows.swapAt(0, index)
        }
        return windows
    }

    public var preferredWindow: CodexQuotaWindow? {
        availableWindows.first
    }

    public var normalizedLimitID: String {
        limitID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    public var isAntigravity: Bool {
        normalizedLimitID == "antigravity"
    }

    public var shortSourcePrefix: String {
        Self.shortSourcePrefix(for: limitID)
    }

    public var fullSourcePrefix: String {
        Self.fullSourcePrefix(for: limitID)
    }

    public var weeklyCardTitle: String {
        Self.weeklyCardTitle(for: limitID)
    }

    private static func resolveBrandKey(limitID: String?, primaryQuotaTool: String? = nil) -> String {
        let fromLimit = limitID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let fromPrimary = primaryQuotaTool?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let raw = !fromLimit.isEmpty ? fromLimit : (!fromPrimary.isEmpty && fromPrimary != "auto" ? fromPrimary : "")
        if raw.isEmpty || raw == "auto" { return "" }
        if raw == "claude_sub2api" { return "claude" }
        return raw
    }

    private static func brandLabel(for key: String) -> String {
        switch key {
        case "codex": return "Codex"
        case "claude": return "Claude"
        case "antigravity": return "Gemini"
        case "kimi": return "Kimi"
        case "gemini": return "Gemini"
        case "grok": return "Grok"
        case "grokbot": return "Grok Bot"
        case "muse": return "Muse Code"
        case "opencode": return "OpenCode"
        case "qwen": return "千问"
        case "cursor": return "Cursor"
        case "pi": return "Pi"
        case "deepseek": return "DeepSeek"
        case "zhipu": return "智谱 GLM"
        default: return key
        }
    }

    public static func shortSourcePrefix(for tool: String?, primaryQuotaTool: String? = nil) -> String {
        let key = resolveBrandKey(limitID: tool, primaryQuotaTool: primaryQuotaTool)
        guard !key.isEmpty else { return "" }
        return "\(brandLabel(for: key)) "
    }

    public static func fullSourcePrefix(for tool: String?, primaryQuotaTool: String? = nil) -> String {
        shortSourcePrefix(for: tool, primaryQuotaTool: primaryQuotaTool)
    }

    public static func weeklyCardTitle(for tool: String?) -> String {
        let key = resolveBrandKey(limitID: tool)
        guard !key.isEmpty else { return "Codex 周额度" }
        return "\(brandLabel(for: key)) 周额度"
    }

    public var fiveHourResetsAtDate: Date? {
        Self.isoDate(fiveHourResetsAt)
    }

    public var weeklyResetsAtDate: Date? {
        Self.isoDate(weeklyResetsAt)
    }

    public var updatedAtDate: Date? {
        Self.isoDate(updatedAt)
    }

    private static func isoString(_ date: Date) -> String {
        SharedDateFormatters.shared.iso8601Fractional.string(from: date)
    }

    private static func isoDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        return SharedDateFormatters.shared.iso8601Date(from: value)
    }
}

public struct TeamQuotaDiagnostic: Codable, Equatable, Sendable {
    public var status: String
    public var checkedAt: String
    public var source: String?
    public var errorCode: String?

    public init(status: String, checkedAt: Date, source: String? = nil, errorCode: String? = nil) {
        self.status = status
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.checkedAt = formatter.string(from: checkedAt)
        self.source = source
        self.errorCode = errorCode
    }
}

public struct TeamUsageProfile: Codable, Equatable, Sendable {
    public var userId: String
    public var userName: String
    public var team: String
    public var role: String
    public var avatar: String
}

public struct TeamUsageSession: Codable, Equatable, Sendable {
    public var userId: String
    public var userName: String
    public var team: String
    public var role: String
    public var avatar: String
    public var deviceId: String
    public var sessionId: String
    public var day: String
    /// UTC calendar bucket used only to reconcile against OpenAI's official daily totals.
    public var utcDay: String
    public var model: String
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var cacheWriteInputTokens: Int
    public var outputTokens: Int
    public var reasoningOutputTokens: Int
    public var totalTokens: Int
    public var updatedAt: String
}

public struct TeamUsagePayload: Codable, Equatable, Sendable {
    public var collector: String
    public var collectedAt: String
    public var profile: TeamUsageProfile
    public var device: TeamDeviceIdentity
    public var client: TeamClientMetadata? = nil
    public var updaterHealth: TeamUpdaterHealth? = nil
    public var quota: TeamQuotaReport?
    public var quotaDiagnostic: TeamQuotaDiagnostic?
    public var officialUsage: OfficialCodexUsageReport?
    public var chatUsage: ChatUsageReport? = nil
    public var computerHistory: ComputerHistoryReport? = nil
    public var humanInputMetadata: HumanInputMetadata? = nil
    public var todayLiveUsage: TodayLiveUsageReport
    public var claudeDailyUsage: [ClaudeDailyTokens]?
    public var toolGatewayDailyUsage: [ToolDailyUsage]? = nil
    public var toolDailyUsage: [ToolDailyUsage]? = nil
    public var toolMemberships: [String: ToolMembership]? = nil
    public var collectorHealth: CollectorHealthReport? = nil
    public var toolInteractionSummary: [TeamSessionInteractionSummary]? = nil
    public var sessionActivity: [TeamSessionActivity]
    public var sessionActivityMode: String?
    public var sessionActivityCutoffDay: String?
    public var interactionSummary: [TeamSessionInteractionSummary]
    public var grindHistory: [TeamGrindHistoryDay]
    public var grindHistoryMode: String
    public var projects: [TeamProjectActivity]
    public var inputEvents: [TeamInputEvent]
    public var sessions: [TeamUsageSession]
    public var usageOnly: Bool? = true

    private enum CodingKeys: String, CodingKey {
        case collector, collectedAt, profile, device, client, updaterHealth, quota, quotaDiagnostic, officialUsage, todayLiveUsage, claudeDailyUsage
        case sessionActivity, sessionActivityMode, sessionActivityCutoffDay, interactionSummary, grindHistory, grindHistoryMode
        case projects, inputEvents, sessions, usageOnly, chatUsage, computerHistory, humanInputMetadata, toolDailyUsage, toolGatewayDailyUsage, toolMemberships, collectorHealth, toolInteractionSummary
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(true, forKey: .usageOnly)
        try container.encode(collector, forKey: .collector)
        try container.encode(collectedAt, forKey: .collectedAt)
        try container.encode(["userId": profile.userId], forKey: .profile)
        try container.encode(["id": device.id], forKey: .device)
        try container.encodeIfPresent(client, forKey: .client)
        try container.encodeIfPresent(updaterHealth, forKey: .updaterHealth)
        try container.encodeIfPresent(quota, forKey: .quota)
        try container.encodeIfPresent(officialUsage, forKey: .officialUsage)
        try container.encodeIfPresent(chatUsage, forKey: .chatUsage)
        try container.encodeIfPresent(computerHistory, forKey: .computerHistory)
        try container.encodeIfPresent(humanInputMetadata, forKey: .humanInputMetadata)
        try container.encode(todayLiveUsage, forKey: .todayLiveUsage)
        try container.encodeIfPresent(claudeDailyUsage, forKey: .claudeDailyUsage)
        try container.encodeIfPresent(toolDailyUsage, forKey: .toolDailyUsage)
        try container.encodeIfPresent(toolGatewayDailyUsage, forKey: .toolGatewayDailyUsage)
        try container.encodeIfPresent(toolMemberships, forKey: .toolMemberships)
        try container.encodeIfPresent(collectorHealth, forKey: .collectorHealth)
        try container.encodeIfPresent(toolInteractionSummary, forKey: .toolInteractionSummary)
        // Retain only daily timestamp bounds. The constant key keeps the existing
        // server protocol compatible without transmitting conversation identities.
        if grindHistoryMode == "interaction_v8" {
            let confirmed = interactionSummary.filter { $0.inputProvenance == "user_submission" }
            let days = Dictionary(grouping: confirmed, by: \.day)
            let timestamps = days.keys.sorted().map { day -> [String: String] in
                let rows = days[day]!
                var row = ["sessionId": "workday", "day": day, "inputProvenance": "user_submission"]
                row["firstDayUserAt"] = rows.compactMap(\.firstDayUserAt).min()
                row["lastDayUserAt"] = rows.compactMap(\.lastDayUserAt).max()
                row["lastNightUserAt"] = rows.compactMap(\.lastNightUserAt).max()
                return row
            }
            try container.encode(timestamps, forKey: .interactionSummary)
            try container.encode("interaction_v8", forKey: .grindHistoryMode)
        } else if !interactionSummary.isEmpty {
            let days = Dictionary(grouping: interactionSummary, by: \.day)
            let timestamps = days.keys.sorted().map { day -> [String: String] in
                let rows = days[day]!
                var row = ["sessionId": "workday", "day": day]
                row["firstDayUserAt"] = rows.compactMap(\.firstDayUserAt).min()
                row["lastDayUserAt"] = rows.compactMap(\.lastDayUserAt).max()
                row["lastNightUserAt"] = rows.compactMap(\.lastNightUserAt).max()
                return row
            }
            try container.encode(timestamps, forKey: .interactionSummary)
            try container.encode("interaction_v7", forKey: .grindHistoryMode)
        }
    }
}

public struct TeamSessionInteractionSummary: Codable, Equatable, Sendable {
    public var sessionId: String
    public var day: String
    public var firstDayUserAt: String?
    public var lastDayUserAt: String?
    public var dayTurnCount: Int
    public var lastNightUserAt: String?
    public var nightTurnCount: Int
    public var inputProvenance: String?

    public init(
        sessionId: String,
        day: String,
        firstDayUserAt: String? = nil,
        lastDayUserAt: String? = nil,
        dayTurnCount: Int = 0,
        lastNightUserAt: String? = nil,
        nightTurnCount: Int = 0,
        inputProvenance: String? = nil
    ) {
        self.sessionId = sessionId
        self.day = day
        self.firstDayUserAt = firstDayUserAt
        self.lastDayUserAt = lastDayUserAt
        self.dayTurnCount = dayTurnCount
        self.lastNightUserAt = lastNightUserAt
        self.nightTurnCount = nightTurnCount
        self.inputProvenance = inputProvenance
    }
}

public struct TeamUsageSyncResult: Codable, Equatable, Sendable {
    public var status: String
    public var accepted: Int
    public var total: Int
    public var inputEventIds: [String]?
    public var sessionActivityModeAccepted: String?
    public var sessionActivityDurable: Bool?
    public var humanInputModeAccepted: String? = nil
    public var humanInputDurable: Bool? = nil
}

public struct TeamServerCapabilities: Codable, Equatable, Sendable {
    public var sessionActivityProtocol: String?

    public var supportsSessionActivityDelta: Bool {
        sessionActivityProtocol == "delta_v1"
    }
}

public struct TeamPresencePayload: Codable, Equatable, Sendable {
    public var collector: String
    public var collectedAt: String
    public var device: TeamDeviceIdentity
    public var lastActiveAt: String?
    public var taskActiveAt: String?
    public var todayLiveUsage: TodayLiveUsageReport?

    private enum CodingKeys: String, CodingKey { case collector, collectedAt, device, lastActiveAt, taskActiveAt, todayLiveUsage }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(collector, forKey: .collector)
        try container.encode(collectedAt, forKey: .collectedAt)
        try container.encodeIfPresent(lastActiveAt, forKey: .lastActiveAt)
        try container.encodeIfPresent(taskActiveAt, forKey: .taskActiveAt)
    }
}

public struct TeamPresenceResult: Codable, Equatable, Sendable {
    public var status: String
    public var receivedAt: String
}

public struct TeamRankingMember: Codable, Equatable, Sendable {
    public struct OfficialUsageSummary: Codable, Equatable, Sendable {
        public var dataThrough: String?
    }

    public struct DeviceSummary: Codable, Equatable, Sendable {
        public var id: String
    }

    public var id: String
    public var name: String
    public var tokens: Int
    public var sessions: Int
    public var streak: Int?
    public var lastActive: String?
    public var lastMessageAt: String?
    public var online: Bool?
    public var grindDay: String?
    public var dayGrindDay: String?
    public var dayGrindTime: String?
    public var nightGrindDay: String?
    public var nightGrindTime: String?
    public var officialUsage: OfficialUsageSummary?
    public var tokenSource: String?
    public var todayLiveUpdatedAt: String?
    public var avatar: String?
    public var weeklyQuota: TeamQuotaReport?
    public var primaryQuotaTool: String? = nil
    public var devices: [DeviceSummary]?
    public var joined: Bool?
    public struct ToolQuotaSummary: Codable, Equatable, Sendable {
        public var remainingPercent: Double
        public var fiveHourRemaining: Double?
        public var sevenDayRemaining: Double?
        public var monthTotalRemaining: Double?
        public var monthCodeRemaining: Double?
        public var resetsAt: String?
        public var sevenDayResetsAt: String?
        public var monthTotalResetsAt: String?
        public var monthCodeResetsAt: String?
        public var observedAt: String?

        public struct Balance: Equatable, Sendable {
            public let label: String
            public let percent: Double
            public let reset: Date?
        }

        public func balances(now: Date = Date()) -> [Balance] {
            let dates = SharedDateFormatters.shared
            if let observedAt {
                guard let date = dates.iso8601Date(from: observedAt),
                      (-60...1800).contains(now.timeIntervalSince(date)) else { return [] }
            }
            let windows: [(String, Double?, String?)] = [
                ("周额度", sevenDayRemaining, sevenDayResetsAt ?? (fiveHourRemaining == nil ? resetsAt : nil)),
                ("月度总额度", monthTotalRemaining, monthTotalResetsAt),
                ("月度代码额度", monthCodeRemaining, monthCodeResetsAt),
                ("5 小时额度", fiveHourRemaining, resetsAt)
            ]
            return windows.compactMap { label, value, stamp in
                guard let value, (0...100).contains(value) else { return nil }
                let reset = stamp.flatMap { dates.iso8601Date(from: $0) }
                guard stamp == nil || (reset.map { $0 > now } ?? false) else { return nil }
                return Balance(label: label, percent: value, reset: reset)
            }
        }
    }

    public var tools: [String]? = nil
    public var toolTokens: [String: Int]? = nil
    public var toolQuotas: [String: ToolQuotaSummary]? = nil

    /// A primary balance and a member's combined total are not evidence of Codex use.
    public var badgeToolGroups: [[String]] {
        var keys = Set(tools ?? [])
        for (tool, count) in toolTokens ?? [:] where count > 0 { keys.insert(tool) }
        for tool in (toolQuotas ?? [:]).keys where tool != "codex" { keys.insert(tool) }
        let ordered = keys.sorted { lhs, rhs in
            let left = toolTokens?[lhs] ?? 0, right = toolTokens?[rhs] ?? 0
            return left == right ? lhs < rhs : left > right
        }
        // One Gemini icon at the first source's position, with separate detail rows.
        let gemini = ordered.filter { $0 == "gemini" || $0 == "antigravity" }
        return ordered.compactMap { tool in
            guard gemini.contains(tool) else { return [tool] }
            return tool == gemini.first ? gemini : nil
        }
    }

    public init(
        id: String,
        name: String,
        tokens: Int = 0,
        sessions: Int = 0,
        streak: Int? = nil,
        lastActive: String? = nil,
        lastMessageAt: String? = nil,
        online: Bool? = nil,
        grindDay: String? = nil,
        dayGrindDay: String? = nil,
        dayGrindTime: String? = nil,
        nightGrindDay: String? = nil,
        nightGrindTime: String? = nil,
        officialUsage: OfficialUsageSummary? = nil,
        tokenSource: String? = nil,
        todayLiveUpdatedAt: String? = nil,
        avatar: String? = nil,
        weeklyQuota: TeamQuotaReport? = nil,
        devices: [DeviceSummary]? = nil,
        joined: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.tokens = tokens
        self.sessions = sessions
        self.streak = streak
        self.lastActive = lastActive
        self.lastMessageAt = lastMessageAt
        self.online = online
        self.grindDay = grindDay
        self.dayGrindDay = dayGrindDay
        self.dayGrindTime = dayGrindTime
        self.nightGrindDay = nightGrindDay
        self.nightGrindTime = nightGrindTime
        self.officialUsage = officialUsage
        self.tokenSource = tokenSource
        self.todayLiveUpdatedAt = todayLiveUpdatedAt
        self.avatar = avatar
        self.weeklyQuota = weeklyQuota
        self.devices = devices
        self.joined = joined
    }

    public var hasEverJoined: Bool {
        if let joined { return joined }
        if tokens > 0 || sessions > 0 { return true }
        if devices?.isEmpty == false { return true }
        if officialUsage != nil || weeklyQuota != nil { return true }
        if todayLiveUpdatedAt?.isEmpty == false { return true }
        if let tokenSource, !tokenSource.isEmpty, tokenSource != "collector" { return true }
        return false
    }
}

/// Activity is deliberately independent of Token accounting and ranking order.
public struct TeamActivitySnapshot: Codable, Sendable {
    public struct Member: Codable, Sendable {
        public var id: String
        public var online: Bool
        public var lastActive: String?
        public var lastMessageAt: String?
    }
    public var members: [Member]

    public func applying(to snapshot: TeamRankingSnapshot) -> TeamRankingSnapshot {
        let activity = Dictionary(members.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var result = snapshot
        for index in result.members.indices {
            if let current = activity[result.members[index].id] {
                result.members[index].online = current.online
                // New activity responses carry the same human timestamp as rankings.
                // Older servers omit lastActive, so retain their cached time fields.
                if let lastActive = current.lastActive {
                    result.members[index].lastActive = lastActive
                    result.members[index].lastMessageAt = current.lastMessageAt
                }
            }
        }
        return result
    }
}

public enum TeamSyncSchedule {
    public static func shouldSync(now: Date, lastSyncAt: Date?, lastActivityAt: Date?, activeInterval: TimeInterval = 300, calendar: Calendar = .current) -> Bool {
        guard let lastSyncAt else { return true }
        if !calendar.isDate(now, inSameDayAs: lastSyncAt) { return true }
        let recentlyActive = lastActivityAt.map { now.timeIntervalSince($0) <= activeInterval } ?? false
        let activitySinceSync = lastActivityAt.map { $0 > lastSyncAt } ?? false
        let interval = recentlyActive || activitySinceSync ? activeInterval : max(900, activeInterval)
        return now.timeIntervalSince(lastSyncAt) >= interval
    }
}

public struct TeamRankingSnapshot: Codable, Equatable, Sendable {
    public var updatedAt: String
    public var members: [TeamRankingMember]

    public func weeklyQuota(for userID: String) -> TeamQuotaReport? {
        members.first { $0.id.caseInsensitiveCompare(userID) == .orderedSame }?.weeklyQuota
    }

    public func quota(for userID: String) -> TeamQuotaReport? {
        weeklyQuota(for: userID)
    }

    public func primaryQuotaTool(for userID: String) -> String? {
        members.first { $0.id.caseInsensitiveCompare(userID) == .orderedSame }?.primaryQuotaTool
    }
}

public struct CodexTeamUsageCollector: Sendable {
    private struct FileCacheEntry: Codable {
        var signature: String
        var profileKey: String
        var records: [TeamUsageSession]
    }

    private struct Usage: Equatable {
        var inputTokens: Int
        var cachedInputTokens: Int
        var cacheWriteInputTokens: Int
        var outputTokens: Int
        var reasoningOutputTokens: Int
        var totalTokens: Int

        func delta(from previous: Usage?) -> Usage {
            guard let previous else { return self }
            return Usage(
                inputTokens: max(0, inputTokens - previous.inputTokens),
                cachedInputTokens: max(0, cachedInputTokens - previous.cachedInputTokens),
                cacheWriteInputTokens: max(0, cacheWriteInputTokens - previous.cacheWriteInputTokens),
                outputTokens: max(0, outputTokens - previous.outputTokens),
                reasoningOutputTokens: max(0, reasoningOutputTokens - previous.reasoningOutputTokens),
                totalTokens: max(0, totalTokens - previous.totalTokens)
            )
        }
    }

    public init() {}

    public func collect(configuration: TeamSyncConfiguration, device: TeamDeviceIdentity) -> [TeamUsageSession] {
        let roots = ["sessions", "archived_sessions"].map { configuration.codexHome.appendingPathComponent($0) }
        let cutoff = Date().addingTimeInterval(-Double(configuration.collectDays) * 86_400)
        let cacheURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wanhe-codex-token/usage-cache.json")
        let oldCache = loadCache(from: cacheURL)
        let profileKey = "v2|\(configuration.userID)|\(device.id)|\(configuration.collectDays)"
        var nextCache: [String: FileCacheEntry] = [:]
        var newest: [String: TeamUsageSession] = [:]
        for root in roots {
            for file in jsonlFiles(under: root, cutoff: cutoff) {
                let signature = fileSignature(file)
                let cached = oldCache[file.path]
                let records: [TeamUsageSession]
                if let cached, cached.signature == signature, cached.profileKey == profileKey {
                    records = cached.records
                } else {
                    records = parseSessionFile(file, configuration: configuration, device: device, cutoff: cutoff)
                }
                nextCache[file.path] = FileCacheEntry(signature: signature, profileKey: profileKey, records: records)
                for record in records {
                    let key = "\(record.sessionId)|\(record.day)|\(record.utcDay)"
                    if newest[key] == nil || record.updatedAt >= newest[key]!.updatedAt { newest[key] = record }
                }
            }
        }
        saveCache(nextCache, to: cacheURL)
        return newest.values.sorted { ($0.day, $0.utcDay, $0.sessionId) < ($1.day, $1.utcDay, $1.sessionId) }
    }

    public func parseSessionData(
        _ data: Data,
        sessionID: String,
        configuration: TeamSyncConfiguration,
        device: TeamDeviceIdentity,
        cutoff: Date = .distantPast
    ) -> [TeamUsageSession] {
        let lines = Array(data).split(separator: 0x0A).map { Data($0) }
        return parseLines(lines, sessionID: sessionID, configuration: configuration, device: device, cutoff: cutoff)
    }

    private func parseSessionFile(
        _ url: URL,
        configuration: TeamSyncConfiguration,
        device: TeamDeviceIdentity,
        cutoff: Date
    ) -> [TeamUsageSession] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        var model = "Codex"
        var previous: Usage?
        var daily: [String: TeamUsageSession] = [:]
        let sessionID = sessionID(from: url)
        var buffer = Data()
        while let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
            buffer.append(chunk)
            var cursor = buffer.startIndex
            while let newline = buffer[cursor...].firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: cursor..<newline)
                autoreleasepool {
                    processLine(
                        line,
                        sessionID: sessionID,
                        configuration: configuration,
                        device: device,
                        cutoff: cutoff,
                        model: &model,
                        previous: &previous,
                        daily: &daily
                    )
                }
                cursor = buffer.index(after: newline)
            }
            if cursor > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<cursor)
            }
        }
        if !buffer.isEmpty {
            processLine(
                buffer,
                sessionID: sessionID,
                configuration: configuration,
                device: device,
                cutoff: cutoff,
                model: &model,
                previous: &previous,
                daily: &daily
            )
        }
        return daily.values.sorted { ($0.day, $0.utcDay) < ($1.day, $1.utcDay) }
    }

    private func parseLines(
        _ lines: [Data],
        sessionID: String,
        configuration: TeamSyncConfiguration,
        device: TeamDeviceIdentity,
        cutoff: Date
    ) -> [TeamUsageSession] {
        var model = "Codex"
        var previous: Usage?
        var daily: [String: TeamUsageSession] = [:]
        for line in lines {
            processLine(
                line,
                sessionID: sessionID,
                configuration: configuration,
                device: device,
                cutoff: cutoff,
                model: &model,
                previous: &previous,
                daily: &daily
            )
        }
        return daily.values.sorted { ($0.day, $0.utcDay) < ($1.day, $1.utcDay) }
    }

    private func processLine(
        _ line: Data,
        sessionID: String,
        configuration: TeamSyncConfiguration,
        device: TeamDeviceIdentity,
        cutoff: Date,
        model: inout String,
        previous: inout Usage?,
        daily: inout [String: TeamUsageSession]
    ) {
        guard let text = String(data: line, encoding: .utf8),
              text.contains("\"token_count\"") || text.contains("\"session_meta\""),
              let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let type = event["type"] as? String
        let payload = event["payload"] as? [String: Any] ?? [:]
        if type == "session_meta" {
            model = string(payload["model"]) ?? string(payload["model_slug"]) ?? model
            return
        }
        guard type == "event_msg", payload["type"] as? String == "token_count",
              let info = payload["info"] as? [String: Any],
              let rawUsage = info["total_token_usage"] as? [String: Any] else { return }
        let current = Usage(
            inputTokens: integer(rawUsage["input_tokens"]),
            cachedInputTokens: integer(rawUsage["cached_input_tokens"]),
            cacheWriteInputTokens: integer(rawUsage["cache_write_input_tokens"]),
            outputTokens: integer(rawUsage["output_tokens"]),
            reasoningOutputTokens: integer(rawUsage["reasoning_output_tokens"]),
            totalTokens: integer(rawUsage["total_tokens"])
        )
        if let previousUsage = previous, current.totalTokens < previousUsage.totalTokens {
            previous = current
            return
        }
        let delta = current.delta(from: previous)
        previous = current
        let timestamp = date(from: event["timestamp"]) ?? Date()
        guard timestamp >= cutoff, delta.totalTokens > 0 else { return }
        let day = dayString(timestamp)
        let utcDay = utcDayString(timestamp)
        let calendarKey = "\(day)|\(utcDay)"
        var record = daily[calendarKey] ?? TeamUsageSession(
            userId: configuration.userID,
            userName: configuration.userName,
            team: configuration.team,
            role: configuration.role,
            avatar: String(configuration.userName.prefix(2)),
            deviceId: device.id,
            sessionId: sessionID,
            day: day,
            utcDay: utcDay,
            model: model,
            inputTokens: 0,
            cachedInputTokens: 0,
            cacheWriteInputTokens: 0,
            outputTokens: 0,
            reasoningOutputTokens: 0,
            totalTokens: 0,
            updatedAt: isoString(timestamp)
        )
        record.model = model
        record.inputTokens += delta.inputTokens
        record.cachedInputTokens += delta.cachedInputTokens
        record.cacheWriteInputTokens += delta.cacheWriteInputTokens
        record.outputTokens += delta.outputTokens
        record.reasoningOutputTokens += delta.reasoningOutputTokens
        record.totalTokens += delta.totalTokens
        record.updatedAt = isoString(timestamp)
        daily[calendarKey] = record
    }

    private func jsonlFiles(under root: URL, cutoff: Date) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return enumerator.compactMap { item in
            guard let url = item as? URL, url.pathExtension == "jsonl",
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  (values.contentModificationDate ?? .distantPast) >= cutoff else { return nil }
            return url
        }
    }

    private func fileSignature(_ url: URL) -> String {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return "" }
        return "\(values.fileSize ?? 0):\((values.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
    }

    private func loadCache(from url: URL) -> [String: FileCacheEntry] {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode([String: FileCacheEntry].self, from: data) else { return [:] }
        return cache
    }

    private func saveCache(_ cache: [String: FileCacheEntry], to url: URL) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }

    private func sessionID(from url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        let pattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        guard let range = name.range(of: pattern, options: .regularExpression) else { return name }
        return String(name[range])
    }

    private func integer(_ value: Any?) -> Int {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) ?? 0 }
        return 0
    }

    private func string(_ value: Any?) -> String? {
        guard let value else { return nil }
        let result = String(describing: value)
        return result.isEmpty ? nil : result
    }

    private func date(from value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return SharedDateFormatters.shared.iso8601Date(from: text)
    }

    private func isoString(_ date: Date) -> String {
        SharedDateFormatters.shared.iso8601Fractional.string(from: date)
    }

    private func dayString(_ date: Date) -> String {
        SharedDateFormatters.shared.shanghaiDay.string(from: date)
    }

    private func utcDayString(_ date: Date) -> String {
        SharedDateFormatters.shared.utcDay.string(from: date)
    }
}

public struct OneTimeUsageBackfillStore: Sendable {
    public static let targetDay = "2026-08-25"

    private let markerURL: URL

    public init(
        markerURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wanhe-codex-token/backfill-2026-08-25-v1.done")
    ) {
        self.markerURL = markerURL
    }

    public var isAcknowledged: Bool {
        FileManager.default.fileExists(atPath: markerURL.path)
    }

    public func prepare(
        configuration: TeamSyncConfiguration,
        device: TeamDeviceIdentity,
        now: Date = Date()
    ) -> [TeamUsageSession] {
        guard !isAcknowledged, localDay(now) > Self.targetDay else { return [] }
        var recoveryConfiguration = configuration
        recoveryConfiguration.collectDays = min(configuration.collectDays, max(2, daysSinceTarget(now) + 2))
        let records = CodexTeamUsageCollector().collect(configuration: recoveryConfiguration, device: device)
        return selectTargetDay(from: records, now: now)
    }

    public func selectTargetDay(from records: [TeamUsageSession], now: Date = Date()) -> [TeamUsageSession] {
        guard !isAcknowledged, localDay(now) > Self.targetDay else { return [] }
        return records.filter { $0.day == Self.targetDay }
    }

    public func acknowledge(now: Date = Date()) {
        try? FileManager.default.createDirectory(
            at: markerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try? formatter.string(from: now).write(to: markerURL, atomically: true, encoding: .utf8)
    }

    private func daysSinceTarget(_ now: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        guard let target = calendar.date(from: DateComponents(year: 2026, month: 8, day: 25)) else { return 2 }
        return max(0, calendar.dateComponents([.day], from: target, to: now).day ?? 0)
    }

    private func localDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_CA")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}

public struct TeamUsageSyncService: Sendable {
    public let configuration: TeamSyncConfiguration

    public init(configuration: TeamSyncConfiguration) {
        self.configuration = configuration
    }

    public var websiteURL: URL {
        var components = URLComponents(url: configuration.endpoint, resolvingAgainstBaseURL: false)
        components?.path = "/"
        components?.query = nil
        components?.fragment = nil
        return components?.url ?? configuration.endpoint
    }

    public func rankingsURL(range: String = "today") -> URL {
        var components = URLComponents(url: websiteURL, resolvingAgainstBaseURL: false)
        components?.path = "/api/rankings"
        components?.queryItems = [URLQueryItem(name: "range", value: range)]
        return components?.url ?? websiteURL
    }

    public var presenceURL: URL {
        var components = URLComponents(url: websiteURL, resolvingAgainstBaseURL: false)
        components?.path = "/api/presence"
        components?.query = nil
        return components?.url ?? websiteURL
    }

    public var healthURL: URL {
        var components = URLComponents(url: websiteURL, resolvingAgainstBaseURL: false)
        components?.path = "/api/health"
        components?.query = nil
        return components?.url ?? websiteURL
    }

    public static func presenceMarkerURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/CodexTrafficLight/last-activity")
    }

    public static func taskActivityMarkerURL(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Application Support/CodexTrafficLight/last-task-activity")
    }

    public func makePresencePayload(lastActiveAt: Date?, taskActiveAt: Date?, now: Date = Date()) -> TeamPresencePayload {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return TeamPresencePayload(
            collector: "wanhe-codex-mac-presence",
            collectedAt: formatter.string(from: now),
            device: TeamDeviceIdentity.current(),
            lastActiveAt: lastActiveAt.map(formatter.string),
            taskActiveAt: taskActiveAt.map(formatter.string),
            todayLiveUsage: nil
        )
    }

    public func makePayload(
        quota: TeamQuotaReport?,
        quotaDiagnostic: TeamQuotaDiagnostic? = nil,
        sessionActivityProtocol: String? = nil,
        toolMemberships: [String: ToolMembership]? = nil,
        manualHealthReport: Bool = false
    ) throws -> TeamUsagePayload {
        let now = Date()
        let device = TeamDeviceIdentity.current()
        // Official account availability must not gate reliable local metadata.
        let officialUsage = try? cachedOfficialUsage()
        let sessionFileIndex = CodexSessionFileIndex(codexHome: configuration.codexHome)
        let nativeUsage = TodayCodexUsageCollector().collect(
            codexHome: configuration.codexHome,
            sessionFileIndex: sessionFileIndex,
            now: now
        )
        DesktopAuxiliaryTokenAudit.collect(now: now)
        NativeReceiptAudit.schedule(configuration: configuration)
        let todayLiveUsage = DotTokenUsageObserver.merging(nativeUsage, codexHome: configuration.codexHome, index: sessionFileIndex)
        TokenCollectionAudit().append([.init(source: "combined", kind: "checkpoint", reason: "snapshot", account: TokenCollectionAudit.account(configuration.codexHome), values: [
            "nativeLocal": nativeUsage.tokens, "nativeUTC": nativeUsage.utcTokens ?? 0,
            "dotLocal": todayLiveUsage.tokens - nativeUsage.tokens, "dotUTC": (todayLiveUsage.utcTokens ?? 0) - (nativeUsage.utcTokens ?? 0),
            "totalLocal": todayLiveUsage.tokens, "totalUTC": todayLiveUsage.utcTokens ?? 0, "utcAvailable": todayLiveUsage.utcTokens == nil ? 0 : 1,
            "pending": todayLiveUsage.pendingTokens ?? 0, "dotSupported": 1, "cloudSupported": 0, "otherSupported": 0])])
        let interactionReport = CodexGrindHistoryCollector().collectIncremental(
            codexHome: configuration.codexHome,
            sessionFileIndex: sessionFileIndex,
            days: min(30, configuration.collectDays),
            now: now
        )
        let pilot = HumanInputIntegration.enabled(configuration: configuration)
        let nativeCoverage: NativeInputCoverage? = {
            guard let start = interactionReport.coverageStartDay, let end = interactionReport.coverageEndDay else { return nil }
            return NativeInputCoverage(complete: interactionReport.coverageComplete, startDay: start, endDay: end, throughAt: interactionReport.coverageThroughAt)
        }()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let codexHealth = CollectorHealthReport.buildCodexHealth(
            codexHome: configuration.codexHome,
            sessionFileIndex: sessionFileIndex,
            todayLiveUsage: todayLiveUsage,
            officialUsage: officialUsage,
            quota: quota,
            now: now
        )
        let toolCollection = ToolTokenUsageCollector().collectWithHealth(
            now: now,
            memberships: toolMemberships,
            manual: manualHealthReport,
            codexHealth: codexHealth
        )
        return TeamUsagePayload(
            collector: "wanhe-codex-mac-menu",
            collectedAt: formatter.string(from: now),
            profile: TeamUsageProfile(
                userId: configuration.userID,
                userName: configuration.userName,
                team: configuration.team,
                role: configuration.role,
                avatar: String(configuration.userName.prefix(2))
            ),
            device: device,
            client: .current,
            updaterHealth: TeamUpdaterHealth.cached(now: now),
            quota: quota,
            quotaDiagnostic: quotaDiagnostic,
            officialUsage: officialUsage,
            chatUsage: ChatUsageCollector.cached(codexHome: configuration.codexHome),
            computerHistory: ComputerHistoryCollector.collect(codexHome: configuration.codexHome, now: now),
            humanInputMetadata: pilot ? HumanInputMetadata(dot: HumanInputIntegration.cachedDot(configuration: configuration, now: now), nativeCoverage: nativeCoverage) : nil,
            todayLiveUsage: todayLiveUsage,
            claudeDailyUsage: nil,
            toolDailyUsage: toolCollection.rows,
            toolMemberships: toolMemberships,
            collectorHealth: toolCollection.health,
            toolInteractionSummary: ToolHumanActivityCollector().collect(now: now),
            sessionActivity: [],
            sessionActivityMode: nil,
            sessionActivityCutoffDay: nil,
            interactionSummary: pilot ? interactionReport.sessions : interactionReport.sessions + interactionReport.legacyUnknownSessions,
            grindHistory: [],
            grindHistoryMode: pilot ? "interaction_v8" : "",
            projects: [],
            inputEvents: [],
            sessions: []
        )
    }

    private func cachedOfficialUsage(now: Date = Date()) throws -> OfficialCodexUsageReport {
        let cacheURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wanhe-codex-token/official-usage.json")
        let cached: OfficialCodexUsageReport? = {
            guard let data = try? Data(contentsOf: cacheURL) else { return nil }
            return try? JSONDecoder().decode(OfficialCodexUsageReport.self, from: data)
        }()
        let maxAge = OfficialUsageRefreshPolicy.cacheAge(for: cached, now: now)
        if let cached,
           let updatedAt = Self.isoDate(cached.updatedAt),
           now.timeIntervalSince(updatedAt) < maxAge {
            return cached
        }
        do {
            let fresh = try OfficialCodexUsageCollector().fetch(now: now)
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(fresh) { try? data.write(to: cacheURL, options: [.atomic]) }
            return fresh
        } catch {
            if let cached { return cached }
            throw error
        }
    }

    private static func isoDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }

    public func sync(
        quota: TeamQuotaReport?,
        quotaDiagnostic: TeamQuotaDiagnostic? = nil,
        manualHealthReport: Bool = false
    ) async throws -> TeamUsageSyncResult {
        let memberships = await ToolMembershipCollector.shared.collect()
        var payload = try makePayload(
            quota: quota,
            quotaDiagnostic: quotaDiagnostic,
            toolMemberships: memberships,
            manualHealthReport: manualHealthReport
        )
        let gateway = await ToolMembershipCollector.shared.gatewayDailyUsage
        payload.toolGatewayDailyUsage = gateway.isEmpty ? nil : gateway
        var request = URLRequest(url: configuration.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TeamUsageSyncError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "unknown"
            throw TeamUsageSyncError.serverRejected(status: http.statusCode, message: message)
        }
        guard let result = try? JSONDecoder().decode(TeamUsageSyncResult.self, from: data),
              result.status == "ok" else {
            throw TeamUsageSyncError.invalidResponse
        }
        if Self.shouldAcknowledgeGrindUpload(payloadMode: payload.grindHistoryMode, result: result) {
            CodexGrindHistoryCollector().acknowledgeUploaded()
        }
        await TokenCollectionAudit().upload(configuration: configuration)
        return result
    }

    public static func shouldAcknowledgeGrindUpload(
        payloadMode: String,
        result: TeamUsageSyncResult
    ) -> Bool {
        payloadMode != "interaction_v8"
            || (result.humanInputModeAccepted == "interaction_v8" && result.humanInputDurable == true)
    }

    private func fetchServerCapabilities() async -> TeamServerCapabilities? {
        var request = URLRequest(url: healthURL)
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        return try? JSONDecoder().decode(TeamServerCapabilities.self, from: data)
    }

    private static func localDayString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_CA")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    public func syncPresence(lastActiveAt: Date?, taskActiveAt: Date?) async throws -> TeamPresenceResult {
        var request = URLRequest(url: presenceURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(makePresencePayload(lastActiveAt: lastActiveAt, taskActiveAt: taskActiveAt))
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TeamUsageSyncError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "unknown"
            throw TeamUsageSyncError.serverRejected(status: http.statusCode, message: message)
        }
        guard let result = try? JSONDecoder().decode(TeamPresenceResult.self, from: data) else {
            throw TeamUsageSyncError.invalidResponse
        }
        return result
    }

    public func fetchInspirationUnreadCount() async throws -> Int {
        let url = websiteURL.appendingPathComponent("api/inspiration/unread")
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw TeamUsageSyncError.invalidResponse
        }
        struct Unread: Decodable { let count: Int }
        return max(0, try JSONDecoder().decode(Unread.self, from: data).count)
    }

    public func fetchExternalAlert() async throws -> ExternalAlert? {
        let url = websiteURL.appendingPathComponent("api/client/alerts")
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw TeamUsageSyncError.invalidResponse
        }
        struct Response: Decodable { let alert: ExternalAlert? }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Response.self, from: data).alert
    }

    public func fetchActivity() async throws -> TeamActivitySnapshot {
        let url = websiteURL.appendingPathComponent("api/activity")
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw TeamUsageSyncError.invalidResponse
        }
        return try JSONDecoder().decode(TeamActivitySnapshot.self, from: data)
    }

    public func fetchRanking(range: String = "today") async throws -> TeamRankingSnapshot {
        var request = URLRequest(url: rankingsURL(range: range))
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(configuration.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw TeamUsageSyncError.invalidResponse
        }
        guard let snapshot = try? JSONDecoder().decode(TeamRankingSnapshot.self, from: data) else {
            throw TeamUsageSyncError.invalidResponse
        }
        return snapshot
    }

    public func fetchRankings(selectedRange: String) async throws -> (selected: TeamRankingSnapshot, highlights: [String: MemberHighlight]) {
        async let today = fetchRanking(range: "today")
        async let week = fetchRanking(range: "week")
        async let month = fetchRanking(range: "month")
        let snapshots = try await (today, week, month)
        let selected = selectedRange == "week" ? snapshots.1 : selectedRange == "month" ? snapshots.2 : snapshots.0
        return (selected, MemberHighlights.calculate(today: snapshots.0, week: snapshots.1, month: snapshots.2, workday: MemberHighlights.workday()))
    }
}

public extension Defaults {
    static let presenceRefreshSeconds: TimeInterval = {
        if let raw = ProcessInfo.processInfo.environment["CODEX_LIGHT_PRESENCE_SECONDS"],
           let seconds = TimeInterval(raw), seconds > 0 { return seconds }
        return 15
    }()

    static let teamSyncRefreshSeconds: TimeInterval = {
        if let raw = ProcessInfo.processInfo.environment["CODEX_LIGHT_TEAM_SYNC_SECONDS"],
           let seconds = TimeInterval(raw), seconds > 0 { return seconds }
        return 5 * 60
    }()
}
