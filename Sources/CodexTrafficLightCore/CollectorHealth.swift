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

    /// Must stay aligned with server `ERROR_CODE_MESSAGES` allowlist in `server/collector-health.mjs`.
    private static let fixedErrorSummaries: [String: String] = [
        "dir_missing": "未找到本地数据目录",
        "sqlite_unavailable": "当前环境不支持本地 SQLite 读取",
        "proto_zero": "已扫描本地记录但未解析出有效 Token",
        "db_locked": "本地对话数据库被占用或读取失败",
        "parse_failed": "部分本地记录文件损坏或解析失败",
        "read_failed": "本地记录文件读取失败",
        "permission_denied": "缺少本地目录读取权限",
        "quota_without_tokens": "官方额度已有消耗但近 7 天本地 Token 为 0，疑似漏采",
        "unknown_error": "采集异常"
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
        } else if mismatch && errorCode == nil {
            errorCode = "quota_without_tokens"
        }
        let errorSummary = safeErrorSummary(for: errorCode)

        let status: String
        if errorCode == "sqlite_unavailable" || errorCode == "permission_denied" || (filesMatched > 0 && filesParsed == 0 && filesFailed > 0) {
            status = "error"
        } else if mismatch || filesFailed > 0 || errorCode == "proto_zero" || errorCode == "read_failed" || errorCode == "parse_failed" || errorCode == "db_locked" {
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

    private struct CodexHealthCacheEntry: Codable {
        var signature: String
        var failureCode: String?
    }

    public static var defaultCodexHealthCacheURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wanhe-codex-token/codex-health-cache.json")
    }

    public static func buildCodexHealth(
        codexHome: URL,
        sessionFileIndex: CodexSessionFileIndex? = nil,
        todayLiveUsage: TodayLiveUsageReport? = nil,
        officialUsage: OfficialCodexUsageReport? = nil,
        quota: TeamQuotaReport? = nil,
        now: Date = Date(),
        cacheURL: URL? = nil
    ) -> CollectorToolHealth {
        let dirs = [
            codexHome.appendingPathComponent("sessions", isDirectory: true),
            codexHome.appendingPathComponent("archived_sessions", isDirectory: true)
        ]
        let scan = scanExtensionCounts(in: dirs)
        let index = sessionFileIndex ?? CodexSessionFileIndex(codexHome: codexHome)
        let unique = index.uniqueFiles()
        let cutoff7dDate = now.addingTimeInterval(-6 * 86_400)
        let resolvedCacheURL = cacheURL ?? defaultCodexHealthCacheURL
        let oldCache = (try? Data(contentsOf: resolvedCacheURL))
            .flatMap { try? JSONDecoder().decode([String: CodexHealthCacheEntry].self, from: $0) } ?? [:]
        var nextCache: [String: CodexHealthCacheEntry] = [:]
        var cacheDirty = false
        var filesFailed = 0
        var firstErrorCode: String?
        for entry in unique where entry.modifiedAt >= cutoff7dDate {
            let key = entry.url.path
            let signature = "v1:\(entry.size):\(entry.modifiedAt.timeIntervalSince1970)"
            let failureCode: String?
            if let cached = oldCache[key], cached.signature == signature {
                failureCode = cached.failureCode
                nextCache[key] = cached
            } else {
                failureCode = inspectCodexJSONLFile(entry.url)
                nextCache[key] = CodexHealthCacheEntry(signature: signature, failureCode: failureCode)
                cacheDirty = true
            }
            if let failureCode {
                filesFailed += 1
                if firstErrorCode == nil {
                    firstErrorCode = failureCode
                }
            }
        }
        if cacheDirty || nextCache.count != oldCache.count {
            if let data = try? JSONEncoder().encode(nextCache) {
                try? FileManager.default.createDirectory(
                    at: resolvedCacheURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? data.write(to: resolvedCacheURL, options: [.atomic])
            }
        }
        let filesMatched = unique.count + index.compressedFiles.count
        let filesParsed = max(0, unique.count - filesFailed)
        let lastErrorCode: String?
        if let firstErrorCode {
            lastErrorCode = firstErrorCode
        } else if scan.dirFound && !index.enumerationComplete {
            lastErrorCode = "read_failed"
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

    /// Inspects a recent Codex `.jsonl` session file for readability and JSON validity.
    /// Returns a server-allowlisted error code when unreadable or containing corrupt lines, or `nil` when healthy.
    private static func inspectCodexJSONLFile(_ url: URL) -> String? {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            return "permission_denied"
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            let nsError = error as NSError
            if (nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoPermissionError)
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EACCES)) {
                return "permission_denied"
            }
            return "read_failed"
        }
        defer { try? handle.close() }

        let maxLineSize = 16 * 1024 * 1024
        var pending = Data()
        var oversized = false
        var nonEmptyLines = 0

        func isValidJSONObjectLine(_ line: Data) -> Bool {
            guard let text = String(data: line, encoding: .utf8) else { return false }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return true }
            nonEmptyLines += 1
            return (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) != nil
        }

        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 64 * 1024)
            } catch {
                return "read_failed"
            }
            guard let chunk, !chunk.isEmpty else { break }
            var start = chunk.startIndex
            for end in chunk.indices where chunk[end] == 0x0A {
                if !oversized, pending.count + (end - start) <= maxLineSize {
                    pending.append(contentsOf: chunk[start..<end])
                    if !isValidJSONObjectLine(pending) {
                        return "parse_failed"
                    }
                }
                pending.removeAll(keepingCapacity: true)
                oversized = false
                start = end + 1
            }
            if !oversized, pending.count + (chunk.endIndex - start) <= maxLineSize {
                pending.append(contentsOf: chunk[start...])
            } else {
                pending.removeAll(keepingCapacity: true)
                oversized = true
            }
        }

        // Ignore an unterminated trailing line after valid lines (in-flight write),
        // but flag a single-line file with no newline that is invalid JSON.
        if nonEmptyLines == 0 && !oversized && !pending.isEmpty {
            let trimmed = String(data: pending, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "invalid"
            if !trimmed.isEmpty && (try? JSONSerialization.jsonObject(with: pending) as? [String: Any]) == nil {
                return "parse_failed"
            }
        }
        return nil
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
