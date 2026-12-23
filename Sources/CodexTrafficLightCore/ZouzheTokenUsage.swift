import Foundation
import SQLite3

/// Reads completed Antigravity turn token usage from Zouzhe's local SQLite state.
/// Only usage counters and timestamps are read; conversation text never leaves this Mac.
public struct ZouzheTokenUsageCollector {
    private struct CacheEntry: Codable {
        var signature: String
        var rows: [ToolDailyUsage]
        var audit: SessionAudit?
    }

    // Session IDs only join local counters in memory. Differences are not billable deltas.
    private struct SessionAudit: Codable {
        let checkedAt: Date
        var matched = 0
        var nativeHigher = 0
        var zouzheHigher = 0
        var equal = 0
        var noNativeCounter = 0
        var missingUsageTurns = 0
        var unlinkedTurns = 0
    }

    private struct TurnPayload: Decodable {
        struct TurnTokenUsage: Decodable {
            let usageStatus: String?
            let inputTokens: Int?
            let cachedInputTokens: Int?
            let cacheCreationTokens: Int?
            let outputTokens: Int?
        }

        struct NativeRef: Decodable { let nativeId: String? }
        let nativeTurnRef: NativeRef?
        let turnTokenUsage: TurnTokenUsage?

        private enum Keys: CodingKey { case nativeTurnRef, turnTokenUsage }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            // The optional join hint must never invalidate a usable counter.
            nativeTurnRef = try? fields.decode(NativeRef.self, forKey: .nativeTurnRef)
            turnTokenUsage = try fields.decodeIfPresent(TurnTokenUsage.self, forKey: .turnTokenUsage)
        }
    }

    private static let maxTokens = 1_000_000_000_000

    public init() {}

    public func collect(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        days: Int = 365,
        nativeSessions: [String: Int]? = nil
    ) -> [ToolDailyUsage] {
        let dbURL = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite")
        let walURL = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite-wal")
        let cacheURL = home.appendingPathComponent(".wanhe-codex-token/zouzhe-usage-cache.json")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return [] }

        let today = SharedDateFormatters.shared.shanghaiDay.string(from: now)
        let signature = "v2:\(days):\(today):\(fileSignature(dbURL)):\(fileSignature(walURL))"
        let cached = loadCache(cacheURL)
        if let cached, cached.signature == signature, nativeSessions == nil || cached.audit != nil {
            return cached.rows
        }

        guard let entry = read(dbURL, now, days, signature, nativeSessions) else {
            // Never replace a successful scan with a partial read or cache a transient failure.
            let cutoff = SharedDateFormatters.shared.shanghaiDay.string(from: now.addingTimeInterval(-Double(days) * 86400))
            return cached?.rows.filter { $0.day >= cutoff && $0.day <= today } ?? []
        }
        saveCache(entry, to: cacheURL)
        return entry.rows
    }

    public func queryCompletedAntigravity(dbURL: URL, now: Date = Date(), days: Int = 365) -> [ToolDailyUsage] {
        read(dbURL, now, days, "", nil)?.rows ?? []
    }

    public func collectGrok(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        days: Int = 365,
        busyTimeoutMs: Int32 = 1000
    ) -> [ToolDailyUsage] {
        let dbURL = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite")
        let walURL = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite-wal")
        let cacheURL = home.appendingPathComponent(".wanhe-codex-token/zouzhe-grok-usage-cache.json")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return [] }

        let today = SharedDateFormatters.shared.shanghaiDay.string(from: now)
        let signature = "v1-grok:\(days):\(today):\(fileSignature(dbURL)):\(fileSignature(walURL))"
        let cached = loadCache(cacheURL)
        if let cached, cached.signature == signature {
            return cached.rows
        }

        guard let rows = readCompletedProvider(
            dbURL: dbURL,
            tool: "grok",
            likePattern: "%grok%",
            now: now,
            days: days,
            busyTimeoutMs: busyTimeoutMs
        ) else {
            // Preserve last known good rows when SQLite is locked/busy; never drop to zero or overwrite cache.
            let cutoff = SharedDateFormatters.shared.shanghaiDay.string(from: now.addingTimeInterval(-Double(days) * 86_400))
            return cached?.rows.filter { $0.day >= cutoff && $0.day <= today } ?? []
        }
        saveCache(CacheEntry(signature: signature, rows: rows, audit: nil), to: cacheURL)
        return rows
    }

    public func queryCompletedProvider(
        dbURL: URL,
        tool: String,
        likePattern: String,
        now: Date = Date(),
        days: Int = 365
    ) -> [ToolDailyUsage] {
        readCompletedProvider(
            dbURL: dbURL,
            tool: tool,
            likePattern: likePattern,
            now: now,
            days: days,
            busyTimeoutMs: 1000
        ) ?? []
    }

    private func readCompletedProvider(
        dbURL: URL,
        tool: String,
        likePattern: String,
        now: Date,
        days: Int,
        busyTimeoutMs: Int32
    ) -> [ToolDailyUsage]? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, max(0, busyTimeoutMs))

        let sql = """
            SELECT provider_turn_id, completed_at, started_at, payload_json
            FROM orchestration_v2_projection_provider_turns
            WHERE LOWER(provider_turn_id) LIKE ? AND status = 'completed'
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (likePattern as NSString).utf8String, -1, nil)

        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let decoder = JSONDecoder()
        var byTurn: [String: ToolDailyUsage] = [:]

        while true {
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { return nil }
            guard let turnPtr = sqlite3_column_text(stmt, 0),
                  let payloadPtr = sqlite3_column_text(stmt, 3) else { continue }
            let turnID = String(cString: turnPtr)
            let completedAt = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let startedAt = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            guard let stamp = completedAt ?? startedAt,
                  let date = SharedDateFormatters.shared.iso8601Date(from: stamp),
                  date >= cutoff, date <= now.addingTimeInterval(300) else { continue }

            let payloadData = Data(String(cString: payloadPtr).utf8)
            guard let parsed = try? decoder.decode(TurnPayload.self, from: payloadData),
                  let usage = parsed.turnTokenUsage,
                  usage.usageStatus == nil || usage.usageStatus == "complete" else { continue }

            let input = max(0, usage.inputTokens ?? 0)
            guard input <= Self.maxTokens else { continue }
            let cached = min(input, max(0, usage.cachedInputTokens ?? 0))
            let cacheWrite = min(max(0, usage.cacheCreationTokens ?? 0), max(0, input - cached))
            let output = max(0, usage.outputTokens ?? 0)
            guard output <= Self.maxTokens, input + output > 0 else { continue }

            let day = SharedDateFormatters.shared.shanghaiDay.string(from: date)
            let row = ToolDailyUsage(
                tool: tool,
                day: day,
                inputTokens: input - cacheWrite,
                cachedInputTokens: cached,
                cacheWriteInputTokens: cacheWrite,
                outputTokens: output
            )
            if row.totalTokens > (byTurn[turnID]?.totalTokens ?? -1) {
                byTurn[turnID] = row
            }
        }

        var daily: [String: ToolDailyUsage] = [:]
        for row in byTurn.values {
            var sum = daily[row.day] ?? ToolDailyUsage(
                tool: tool, day: row.day,
                inputTokens: 0, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 0
            )
            sum.inputTokens += row.inputTokens
            sum.cachedInputTokens += row.cachedInputTokens
            sum.cacheWriteInputTokens += row.cacheWriteInputTokens
            sum.outputTokens += row.outputTokens
            daily[row.day] = sum
        }
        return daily.values.filter { $0.totalTokens > 0 }.sorted { $0.day < $1.day }
    }

    private func read(_ dbURL: URL, _ now: Date, _ days: Int, _ signature: String,
                      _ nativeSessions: [String: Int]?) -> CacheEntry? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        let sql = """
            SELECT provider_turn_id, completed_at, started_at, payload_json
            FROM orchestration_v2_projection_provider_turns
            WHERE provider_turn_id LIKE '%antigravity%' AND status = 'completed'
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
        let decoder = JSONDecoder()
        var byTurn: [String: ToolDailyUsage] = [:]

        var audit = SessionAudit(checkedAt: now)
        var sessions: [String: Int] = [:]
        while true {
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { return nil }
            guard let turnPtr = sqlite3_column_text(stmt, 0),
                  let payloadPtr = sqlite3_column_text(stmt, 3) else { continue }
            let turnID = String(cString: turnPtr)
            let completedAt = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let startedAt = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            guard let stamp = completedAt ?? startedAt,
                  let date = SharedDateFormatters.shared.iso8601Date(from: stamp),
                  date >= cutoff, date <= now.addingTimeInterval(300) else { continue }

            let payloadData = Data(String(cString: payloadPtr).utf8)
            let parsed = try? decoder.decode(TurnPayload.self, from: payloadData)
            var session: String?
            if nativeSessions != nil {
                if let id = parsed?.nativeTurnRef?.nativeId, let marker = id.range(of: ":turn:", options: .backwards),
                   marker.lowerBound > id.startIndex, Int(id[marker.upperBound...]) != nil {
                    session = String(id[..<marker.lowerBound])
                    if let session, sessions[session] == nil { sessions[session] = 0 }
                } else {
                    audit.unlinkedTurns += 1
                }
            }
            guard let usage = parsed?.turnTokenUsage, usage.usageStatus == "complete" else {
                audit.missingUsageTurns += 1
                continue
            }

            let input = usage.inputTokens ?? 0
            guard (0...Self.maxTokens).contains(input) else { audit.missingUsageTurns += 1; continue }
            let cached = min(input, max(0, usage.cachedInputTokens ?? 0))
            // T3 includes cache reads and writes in input. Our daily row adds writes separately.
            let cacheWrite = min(max(0, usage.cacheCreationTokens ?? 0), max(0, input - cached))
            let output = usage.outputTokens ?? 0
            guard (0...Self.maxTokens).contains(output),
                  input + output > 0 else { audit.missingUsageTurns += 1; continue }

            let day = SharedDateFormatters.shared.shanghaiDay.string(from: date)
            let row = ToolDailyUsage(
                tool: "antigravity",
                day: day,
                inputTokens: input - cacheWrite,
                cachedInputTokens: cached,
                cacheWriteInputTokens: cacheWrite,
                outputTokens: output
            )
            if row.totalTokens > (byTurn[turnID]?.totalTokens ?? -1) {
                if let session {
                    sessions[session, default: 0] += row.totalTokens - (byTurn[turnID]?.totalTokens ?? 0)
                }
                byTurn[turnID] = row
            }
        }

        var daily: [String: ToolDailyUsage] = [:]
        for row in byTurn.values {
            var sum = daily[row.day] ?? ToolDailyUsage(
                tool: "antigravity", day: row.day,
                inputTokens: 0, cachedInputTokens: 0, cacheWriteInputTokens: 0, outputTokens: 0
            )
            sum.inputTokens += row.inputTokens
            sum.cachedInputTokens += row.cachedInputTokens
            sum.cacheWriteInputTokens += row.cacheWriteInputTokens
            sum.outputTokens += row.outputTokens
            daily[row.day] = sum
        }
        if let nativeSessions {
            for (id, tokens) in sessions {
                guard let native = nativeSessions[id] else { audit.noNativeCounter += 1; continue }
                audit.matched += 1
                if native > tokens { audit.nativeHigher += 1 }
                else if native < tokens { audit.zouzheHigher += 1 }
                else { audit.equal += 1 }
            }
        }
        let rows = daily.values.filter { $0.totalTokens > 0 }.sorted { $0.day < $1.day }
        return CacheEntry(signature: signature, rows: rows, audit: nativeSessions == nil ? nil : audit)
    }

    private func fileSignature(_ url: URL) -> String {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return "0:0" }
        return "\(values.fileSize ?? 0):\((values.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
    }

    private func loadCache(_ url: URL) -> CacheEntry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CacheEntry.self, from: data)
    }

    private func saveCache(_ entry: CacheEntry, to url: URL) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}
