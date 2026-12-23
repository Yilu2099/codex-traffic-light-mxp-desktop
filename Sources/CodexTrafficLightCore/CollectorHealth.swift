import Foundation

/// Sanitized, lightweight (<2KB) health summary for local tool collectors.
/// Contains only counts, safe file extensions, numeric percentages, and bounded error codes.
/// Never includes conversation text, file paths, usernames, credentials, or cookies.
public struct CollectorToolHealth: Codable, Equatable, Sendable {
    public var status: String
    public var dirFound: Bool
    public var extCounts: [String: Int]
    public var filesMatched: Int
    public var filesParsed: Int
    public var filesFailed: Int
    public var todayTokens: Int
    public var recent7dTokens: Int
    public var quotaUsedPct: Double?
    public var quotaMismatch: Bool
    public var lastErrorCode: String?
    public var lastErrorSummary: String?

    public init(
        status: String,
        dirFound: Bool,
        extCounts: [String: Int] = [:],
        filesMatched: Int = 0,
        filesParsed: Int = 0,
        filesFailed: Int = 0,
        todayTokens: Int = 0,
        recent7dTokens: Int = 0,
        quotaUsedPct: Double? = nil,
        quotaMismatch: Bool = false,
        lastErrorCode: String? = nil,
        lastErrorSummary: String? = nil
    ) {
        self.status = status
        self.dirFound = dirFound
        self.extCounts = extCounts
        self.filesMatched = filesMatched
        self.filesParsed = filesParsed
        self.filesFailed = filesFailed
        self.todayTokens = todayTokens
        self.recent7dTokens = recent7dTokens
        self.quotaUsedPct = quotaUsedPct
        self.quotaMismatch = quotaMismatch
        self.lastErrorCode = lastErrorCode
        self.lastErrorSummary = lastErrorSummary
    }
}

public struct CollectorHealthReport: Codable, Equatable, Sendable {
    public var collectedAt: String
    public var manual: Bool
    public var tools: [String: CollectorToolHealth]

    public init(collectedAt: String, manual: Bool = false, tools: [String: CollectorToolHealth]) {
        self.collectedAt = collectedAt
        self.manual = manual
        self.tools = tools
    }

    public static func sanitizeExtCounts(_ raw: [String: Int], limit: Int = 8) -> [String: Int] {
        var clean: [String: Int] = [:]
        for (ext, count) in raw where count > 0 {
            let lowered = ext.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !lowered.isEmpty, lowered.count <= 12,
                  lowered.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { continue }
            clean[lowered, default: 0] += count
        }
        if clean.count <= limit { return clean }
        let top = clean.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
        }.prefix(limit)
        return Dictionary(uniqueKeysWithValues: top.map { ($0.key, $0.value) })
    }

    public static func scanExtensionCounts(in dirs: [URL], maxDepth: Int = 3, maxFiles: Int = 500) -> (dirFound: Bool, extCounts: [String: Int]) {
        let fm = FileManager.default
        var dirFound = false
        var counts: [String: Int] = [:]
        var seenDirs = Set<String>()
        var visited = 0

        func walk(_ dir: URL, depth: Int) {
            guard depth <= maxDepth, visited < maxFiles else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items {
                if visited >= maxFiles { break }
                guard let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]),
                      vals.isSymbolicLink != true else { continue }
                if vals.isDirectory == true {
                    walk(item, depth: depth + 1)
                } else if vals.isRegularFile == true {
                    visited += 1
                    let ext = item.pathExtension.lowercased()
                    if !ext.isEmpty {
                        counts[ext, default: 0] += 1
                    }
                }
            }
        }

        for dir in dirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            dirFound = true
            let canonical = dir.resolvingSymlinksInPath().path
            guard seenDirs.insert(canonical).inserted else { continue }
            walk(dir, depth: 0)
        }
        return (dirFound, sanitizeExtCounts(counts))
    }

    public static func maxQuotaUsedPct(from membership: ToolMembership?) -> Double? {
        guard let windows = membership?.windows, !windows.isEmpty else { return nil }
        let preferredKeys = Set(["seven_day", "weekly", "five_hour", "5h", "7d", "month_total", "month_code", "monthly"])
        let preferred = windows.filter { preferredKeys.contains($0.key.lowercased()) }
        let pool = preferred.isEmpty ? windows : preferred
        guard let maxVal = pool.map(\.usedPercent).filter({ $0.isFinite && (0...100).contains($0) }).max() else {
            return nil
        }
        return (maxVal * 10).rounded() / 10
    }

    public static let quotaMismatchMinUsedPct: Double = 5.0

    private static let fixedErrorSummaries: [String: String] = [
        "dir_missing": "未找到本地数据目录",
        "file_unreadable": "部分本地日志文件无法读取",
        "json_parse_failed": "部分本地日志解析失败",
        "db_locked": "部分对话数据库被占用或读取失败",
        "sqlite_unavailable": "本地数据库不可用或读取失败",
        "proto_zero": "已扫描对话目录但未解析出 Token",
        "partial_scan": "部分本地目录扫描不完整",
        "unknown_error": "本地采集遇到未知异常"
    ]

    public static func sanitizeErrorCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if fixedErrorSummaries[trimmed] != nil {
            return trimmed
        }
        return "unknown_error"
    }

    public static func safeErrorSummary(for errorCode: String?) -> String? {
        guard let code = sanitizeErrorCode(errorCode) else { return nil }
        return fixedErrorSummaries[code]
    }

    public static func sanitizedSyncErrorCode(for error: Error) -> String {
        if let syncError = error as? TeamUsageSyncError {
            switch syncError {
            case .invalidConfiguration:
                return "sync_invalid_config"
            case .invalidEndpoint:
                return "sync_invalid_endpoint"
            case .serverRejected(let status, _):
                return "sync_http_\(max(0, status))"
            case .invalidResponse:
                return "sync_invalid_response"
            }
        }
        if let urlError = error as? URLError {
            return "sync_url_\(urlError.code.rawValue)"
        }
        let nsError = error as NSError
        return "sync_os_\(nsError.code)"
    }

    public static func evaluateTool(
        dirFound: Bool,
        extCounts: [String: Int],
        filesMatched: Int,
        filesParsed: Int,
        filesFailed: Int,
        todayTokens: Int,
        recent7dTokens: Int,
        quotaUsedPct: Double?,
        lastErrorCode: String? = nil,
        lastErrorSummary: String? = nil
    ) -> CollectorToolHealth {
        _ = lastErrorSummary // Never trust arbitrary caller text; only emit fixed safe summaries.
        let safeExt = sanitizeExtCounts(extCounts)
        let usedPct = quotaUsedPct.flatMap { $0.isFinite && (0...100).contains($0) ? ($0 * 10).rounded() / 10 : nil }
        let mismatch = (usedPct ?? 0) >= quotaMismatchMinUsedPct && recent7dTokens == 0

        var errorCode = sanitizeErrorCode(lastErrorCode)
        if !dirFound && errorCode == nil {
            errorCode = "dir_missing"
        }
        let errorSummary = safeErrorSummary(for: errorCode)

        let status: String
        if errorCode == "sqlite_unavailable" || (filesMatched > 0 && filesParsed == 0 && filesFailed > 0) {
            status = "error"
        } else if mismatch || filesFailed > 0 || errorCode == "proto_zero" || errorCode == "partial_scan" {
            status = "warn"
        } else if recent7dTokens > 0 || filesParsed > 0 {
            status = "ok"
        } else {
            status = "empty"
        }

        return CollectorToolHealth(
            status: status,
            dirFound: dirFound,
            extCounts: safeExt,
            filesMatched: max(0, filesMatched),
            filesParsed: max(0, filesParsed),
            filesFailed: max(0, filesFailed),
            todayTokens: max(0, todayTokens),
            recent7dTokens: max(0, recent7dTokens),
            quotaUsedPct: usedPct,
            quotaMismatch: mismatch,
            lastErrorCode: errorCode,
            lastErrorSummary: errorSummary
        )
    }

    public static func buildCodexHealth(
        codexHome: URL,
        sessionFileIndex: CodexSessionFileIndex? = nil,
        todayLiveUsage: TodayLiveUsageReport? = nil,
        officialUsage: OfficialCodexUsageReport? = nil,
        quota: TeamQuotaReport? = nil,
        now: Date = Date()
    ) -> CollectorToolHealth {
        let dirs = [
            codexHome.appendingPathComponent("sessions", isDirectory: true),
            codexHome.appendingPathComponent("archived_sessions", isDirectory: true)
        ]
        let scan = scanExtensionCounts(in: dirs)
        let index = sessionFileIndex ?? CodexSessionFileIndex(codexHome: codexHome)
        let unique = index.uniqueFiles()
        let cutoff7dDate = now.addingTimeInterval(-6 * 86_400)
        var unreadableCount = 0
        for entry in unique where entry.modifiedAt >= cutoff7dDate {
            if !FileManager.default.isReadableFile(atPath: entry.url.path) {
                unreadableCount += 1
            }
        }
        let filesMatched = unique.count + index.compressedFiles.count
        let filesParsed = max(0, unique.count - unreadableCount)
        let filesFailed = unreadableCount
        let lastErrorCode: String?
        if unreadableCount > 0 {
            lastErrorCode = "file_unreadable"
        } else if scan.dirFound && !index.enumerationComplete {
            lastErrorCode = "partial_scan"
        } else {
            lastErrorCode = nil
        }

        let today = SharedDateFormatters.shared.shanghaiDay.string(from: now)
        let cutoff7d = SharedDateFormatters.shared.shanghaiDay.string(from: cutoff7dDate)
        let todayTokens = (todayLiveUsage?.day == today) ? max(0, todayLiveUsage?.tokens ?? 0) : 0
        var byDay: [String: Int] = [:]
        if let buckets = officialUsage?.dailyUsageBuckets {
            for bucket in buckets where bucket.startDate >= cutoff7d && bucket.startDate <= today && bucket.tokens > 0 {
                byDay[bucket.startDate] = max(byDay[bucket.startDate] ?? 0, bucket.tokens)
            }
        }
        if todayTokens > 0 {
            byDay[today] = max(byDay[today] ?? 0, todayTokens)
        }
        let recent7dTokens = byDay.values.reduce(0, +)

        let quotaCandidates: [Double] = [
            quota?.weeklyUsedPercent.map(Double.init) ?? quota?.weeklyRemainingPercent.map { Double(max(0, min(100, 100 - $0))) },
            quota?.fiveHourUsedPercent.map(Double.init) ?? quota?.fiveHourRemainingPercent.map { Double(max(0, min(100, 100 - $0))) }
        ].compactMap { $0 }
        let quotaUsedPct = quotaCandidates.max()

        return evaluateTool(
            dirFound: scan.dirFound,
            extCounts: scan.extCounts,
            filesMatched: filesMatched,
            filesParsed: filesParsed,
            filesFailed: filesFailed,
            todayTokens: todayTokens,
            recent7dTokens: recent7dTokens,
            quotaUsedPct: quotaUsedPct,
            lastErrorCode: lastErrorCode
        )
    }

    public static func build(
        now: Date = Date(),
        manual: Bool = false,
        toolDailyUsage: [ToolDailyUsage],
        memberships: [String: ToolMembership]? = nil,
        rawDiagnostics: [String: RawToolDiagnostic]
    ) -> CollectorHealthReport {
        let today = SharedDateFormatters.shared.shanghaiDay.string(from: now)
        let cutoff7d = SharedDateFormatters.shared.shanghaiDay.string(from: now.addingTimeInterval(-6 * 86_400))

        var todayByTool: [String: Int] = [:]
        var recent7dByTool: [String: Int] = [:]
        for row in toolDailyUsage where row.totalTokens > 0 {
            if row.day == today {
                todayByTool[row.tool, default: 0] += row.totalTokens
            }
            if row.day >= cutoff7d && row.day <= today {
                recent7dByTool[row.tool, default: 0] += row.totalTokens
            }
        }

        var tools: [String: CollectorToolHealth] = [:]
        for (tool, diag) in rawDiagnostics {
            let todayTok = todayByTool[tool] ?? 0
            let recentTok = recent7dByTool[tool] ?? 0
            let quotaPct = maxQuotaUsedPct(from: memberships?[tool])
            tools[tool] = evaluateTool(
                dirFound: diag.dirFound,
                extCounts: diag.extCounts,
                filesMatched: diag.filesMatched,
                filesParsed: diag.filesParsed,
                filesFailed: diag.filesFailed,
                todayTokens: todayTok,
                recent7dTokens: recentTok,
                quotaUsedPct: quotaPct,
                lastErrorCode: diag.lastErrorCode,
                lastErrorSummary: diag.lastErrorSummary
            )
        }

        return CollectorHealthReport(
            collectedAt: SharedDateFormatters.shared.iso8601Fractional.string(from: now),
            manual: manual,
            tools: tools
        )
    }
}

public struct RawToolDiagnostic: Equatable, Sendable {
    public var dirFound: Bool
    public var extCounts: [String: Int]
    public var filesMatched: Int
    public var filesParsed: Int
    public var filesFailed: Int
    public var adjustedRecords: Int
    public var lastErrorCode: String?
    public var lastErrorSummary: String?

    public init(
        dirFound: Bool = false,
        extCounts: [String: Int] = [:],
        filesMatched: Int = 0,
        filesParsed: Int = 0,
        filesFailed: Int = 0,
        adjustedRecords: Int = 0,
        lastErrorCode: String? = nil,
        lastErrorSummary: String? = nil
    ) {
        self.dirFound = dirFound
        self.extCounts = extCounts
        self.filesMatched = filesMatched
        self.filesParsed = filesParsed
        self.filesFailed = filesFailed
        self.adjustedRecords = adjustedRecords
        self.lastErrorCode = lastErrorCode
        self.lastErrorSummary = lastErrorSummary
    }
}
