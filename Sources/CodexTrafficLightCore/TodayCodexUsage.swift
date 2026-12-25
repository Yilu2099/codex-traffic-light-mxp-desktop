import Foundation
import CoreFoundation

public struct TodayLiveUsageReport: Codable, Equatable, Sendable {
    public var day: String
    public var tokens: Int
    /// Tokens appended since the current UTC day began. The server uses this
    /// continuation to join official settled buckets without changing the
    /// user-facing local calendar day.
    public var utcDay: String?
    public var utcTokens: Int?
    public var updatedAt: String
    public var source: String
    /// Version 4 validates every appended turn and reports suspicious usage
    /// separately. Version 3 is reserved for the earlier manual audit repair.
    public var counterVersion: Int?
    /// Parser/anomaly-isolation capability. This is deliberately independent
    /// from counterVersion, which controls same-day replacement authority.
    public var validationVersion: Int?
    /// Confirmed usage in the trailing 30 minutes. Quarantined usage is kept
    /// only in `pendingTokens`, so one bad event cannot freeze later work.
    public var recent30MinuteTokens: Int?
    /// Suspicious usage observed on this local calendar day. It is never
    /// included in `tokens` or `utcTokens`.
    public var pendingTokens: Int?
    public var anomalyCount: Int?
    /// Bounded UTC event-time diagnostics, independent of ranking replacement authority.
    public var utcDailyUsage: [UTCDailyUsageReport]?

    public init(
        day: String,
        tokens: Int,
        utcDay: String? = nil,
        utcTokens: Int? = nil,
        updatedAt: String,
        source: String = "local_live_increment",
        counterVersion: Int? = 4,
        validationVersion: Int? = 4,
        recent30MinuteTokens: Int? = 0,
        pendingTokens: Int? = 0,
        anomalyCount: Int? = 0,
        utcDailyUsage: [UTCDailyUsageReport]? = nil
    ) {
        self.day = day
        self.tokens = max(0, tokens)
        self.utcDay = utcDay
        self.utcTokens = utcTokens.map { max(0, $0) }
        self.updatedAt = updatedAt
        self.source = source
        self.counterVersion = counterVersion
        self.validationVersion = validationVersion
        self.recent30MinuteTokens = recent30MinuteTokens.map { max(0, $0) }
        self.pendingTokens = pendingTokens.map { max(0, $0) }
        self.anomalyCount = anomalyCount.map { max(0, $0) }
        self.utcDailyUsage = utcDailyUsage
    }
}

/// Counts only token usage events appended after the collector starts. Existing files are
/// baselined at EOF, so historical conversations are never rescanned.
public struct TodayCodexUsageCollector: Sendable {
    private struct RecentTokenEvent: Codable {
        var timestamp: String
        var tokens: Int
        var confirmed: Bool
    }

    private struct State: Codable {
        var auditVersion: Int?
        var repairedMixedCounters: Bool?
        var repairedCompactionReceipts: Bool?
        var repairedRateLimits: Bool?
        var initialized: Bool
        var day: String
        var tokens: Int
        var utcDay: String?
        var utcTokens: Int?
        var utcBaselineComplete: Bool?
        var updatedAt: String
        var fileOffsets: [String: Int64]
        var sessionCumulativeTokens: [String: Int]
        var importedTurns: [String: Bool]?
        var pendingCompactionUsage: [String: CandidateEvent]?
        var observedCompactionRequests: [String: String]?
        var nativeReceipts: [String: NativeUsageReceipt]?
        var eventValidationVersion: Int?
        /// Separate from the parser version: only a fresh day may claim v4's
        /// authority to replace a lower same-day server counter.
        var reportCounterVersion: Int?
        var pendingTokens: Int?
        var anomalyCount: Int?
        var recentEvents: [RecentTokenEvent]?
        var utcDailyLedger: UTCDailyUsageLedger?
    }

    private struct UsageSample {
        var inputTokens: Int?
        var cachedInputTokens: Int?
        var cacheWriteInputTokens: Int?
        var outputTokens: Int?
        var reasoningOutputTokens: Int?
        var totalTokens: Int
        var componentsPresent: Bool
        var componentsValid: Bool
        var hasComponentMismatch: Bool
    }

    private struct CandidateEvent: Codable {
        var timestamp: Date
        var tokens: Int
        var structurallyValid: Bool
        var audit: TokenCollectionAudit.Record
        var alternateEventKey: String? = nil
        var isCompaction: Bool = false
        var responseID: String? = nil
        var compactionUsage: [String: Int]? = nil
    }

    private struct AppendedUsageResult {
        var events: [CandidateEvent]
        var nextOffset: Int64
        var cumulative: Int?
        var importedTurn: Bool = false
        var audit: [TokenCollectionAudit.Record] = []
        var alternateKeys: Set<String> = []
        var pendingCompaction: CandidateEvent? = nil
        var receipt = NativeUsageReceipt()
        var consumedCompactions: [String: String] = [:]
        var coverageComplete = true
    }

    /// Loose overflow ceiling only; never reject valid turns against a tight model_context_window.
    private static let overflowMaximumSingleEventTokens = 1_000_000_000
    private static let recentWindow: TimeInterval = 30 * 60

    private let stateURL: URL
    private let timeZone: TimeZone

    public init(
        stateURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".wanhe-codex-token/today-live.json"),
        timeZone: TimeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
    ) {
        self.stateURL = stateURL
        self.timeZone = timeZone
    }

    public func collect(codexHome: URL, now: Date = Date()) -> TodayLiveUsageReport {
        collect(
            codexHome: codexHome,
            sessionFileIndex: CodexSessionFileIndex(codexHome: codexHome),
            now: now
        )
    }

    /// Reads the small persisted counter without enumerating or opening any
    /// Codex session file. Presence heartbeats use this as a lightweight
    /// fallback when a full team payload is still being prepared.
    public func cachedReport(now: Date = Date()) -> TodayLiveUsageReport? {
        guard let state = loadState(), state.initialized, state.day == dayString(now) else { return nil }
        let utcDay = utcDayString(now)
        let cutoff = now.addingTimeInterval(-Self.recentWindow)
        let latestAllowed = now.addingTimeInterval(5 * 60)
        let recent = (state.recentEvents ?? []).filter {
            guard let timestamp = isoDate($0.timestamp) else { return false }
            return timestamp >= cutoff && timestamp <= latestAllowed
        }
        return TodayLiveUsageReport(
            day: state.day,
            tokens: state.tokens,
            utcDay: state.utcBaselineComplete == true && state.utcDay == utcDay ? utcDay : nil,
            utcTokens: state.utcBaselineComplete == true && state.utcDay == utcDay ? state.utcTokens : nil,
            updatedAt: state.updatedAt,
            counterVersion: state.reportCounterVersion ?? 2,
            validationVersion: state.eventValidationVersion ?? 4,
            recent30MinuteTokens: recent.reduce(0) { $1.confirmed ? $0 + $1.tokens : $0 },
            pendingTokens: state.pendingTokens ?? 0,
            anomalyCount: state.anomalyCount ?? 0,
            utcDailyUsage: state.utcDailyLedger?.reports(now: isoDate(state.updatedAt) ?? now)
        )
    }

    /// Uses a caller-owned metadata snapshot so a team sync does not enumerate
    /// the same Codex directory once per collector.
    public func collect(
        codexHome: URL,
        sessionFileIndex: CodexSessionFileIndex,
        now: Date = Date()
    ) -> TodayLiveUsageReport {
        let day = dayString(now)
        let utcDay = utcDayString(now)
        let loadedState = loadState()
        let files = recentJSONLFiles(sessionFileIndex: sessionFileIndex,
            unreadSince: loadedState?.utcDailyLedger?.throughAt, now: now)
        let audit = TokenCollectionAudit(root: stateURL.deletingLastPathComponent().appendingPathComponent("token-audit"))
        let account = TokenCollectionAudit.account(codexHome)
        var observations: [TokenCollectionAudit.Record] = []
        let needsAuditBaseline = loadedState?.auditVersion != 1
        if needsAuditBaseline, let loadedState {
            for file in files {
                var values = ["offset": Int(loadedState.fileOffsets[file.stableKey] ?? 0)]
                values["cumulative"] = loadedState.sessionCumulativeTokens[sessionID(file)]
                observations.append(.init(source: nativeSource(file.url), kind: "baseline", reason: "audit_enabled", key: TokenCollectionAudit.hash(sessionID(file)), account: account, values: values, now: now))
            }
        }
        var state = loadedState ?? State(
            initialized: false,
            day: day,
            tokens: 0,
            utcDay: utcDay,
            utcTokens: 0,
            utcBaselineComplete: false,
            updatedAt: isoString(now),
            fileOffsets: [:],
            sessionCumulativeTokens: [:],
            eventValidationVersion: 6,
            reportCounterVersion: 4,
            pendingTokens: 0,
            anomalyCount: 0,
            recentEvents: []
        )
        var stateChanged = loadedState == nil
        if state.utcDailyLedger == nil {
            state.utcDailyLedger = UTCDailyUsageLedger(now: now, seedDay: state.utcDay, seedTokens: state.utcTokens)
            stateChanged = true
        }
        let presentKeys = Set(sessionFileIndex.files.flatMap { [$0.stableKey, $0.path] })
        var fullyRead = sessionFileIndex.enumerationComplete && state.fileOffsets.keys.allSatisfy { presentKeys.contains($0) }
        if (state.eventValidationVersion ?? 0) < 4 {
            // Preserve the already reported counter. Rebuilding every active
            // file can exceed the sync watchdog; v4 validates all new tails.
            state.eventValidationVersion = 4
            // A legacy same-day total may still contain the spike that an
            // operator already repaired as server-side v3. Do not relabel it
            // as v4 and resurrect the bad value.
            state.reportCounterVersion = state.reportCounterVersion ?? 2
            state.pendingTokens = state.pendingTokens ?? 0
            state.anomalyCount = state.anomalyCount ?? 0
            state.recentEvents = state.recentEvents ?? []
            stateChanged = true
        }

        if state.day != day {
            state.day = day
            state.tokens = 0
            state.reportCounterVersion = 4
            state.pendingTokens = 0
            state.anomalyCount = 0
            stateChanged = true
        }
        if state.utcDay == nil {
            // A pre-1.2.75 state has no trustworthy UTC-day baseline. Start
            // tracking now, but do not report it as complete until rollover.
            state.utcDay = utcDay
            state.utcTokens = 0
            state.utcBaselineComplete = false
            stateChanged = true
        } else if state.utcDay != utcDay {
            state.utcDay = utcDay
            state.utcTokens = 0
            state.utcBaselineComplete = true
            stateChanged = true
        }

        if state.initialized, state.repairedMixedCounters != true {
            stateChanged = repairMixedCounters(&state, files: files, audit: audit, account: account, now: now) || stateChanged
        }
        if state.initialized, state.repairedCompactionReceipts != true {
            stateChanged = repairCompactionUsage(&state, files: sessionFileIndex.uniqueFiles(modifiedSince: now.addingTimeInterval(-2 * 86400)), audit: audit, account: account, now: now) || stateChanged
        }
        if state.initialized, state.repairedRateLimits != true {
            stateChanged = repairRateLimitedUsage(&state, files: sessionFileIndex.uniqueFiles(modifiedSince: now.addingTimeInterval(-2 * 86400)), audit: audit, account: account, now: now) || stateChanged
        }
        if state.repairedMixedCounters == true, (state.eventValidationVersion ?? 0) < 5,
           FileManager.default.fileExists(atPath: stateURL.appendingPathExtension("before-mixed-counter-repair").path) {
            state.eventValidationVersion = 5
            stateChanged = true
        }
        if !state.initialized {
            for file in files {
                state.fileOffsets[file.stableKey] = file.size
                observations.append(.init(source: nativeSource(file.url), kind: "baseline", reason: "first_existing", key: TokenCollectionAudit.hash(sessionID(file)), account: account, values: ["offset": Int(file.size)], now: now))
            }
            state.initialized = true
            state.eventValidationVersion = 6
            state.reportCounterVersion = 4
            stateChanged = true
        } else {
            let previousUpdate = isoDate(state.updatedAt) ?? now
            var candidates: [CandidateEvent] = []
            for file in files {
                let key = file.stableKey
                let size = file.size
                let legacyOffset = state.fileOffsets[file.path]
                let knownOffset = state.fileOffsets[key] ?? legacyOffset
                if state.fileOffsets[key] == nil, let legacyOffset {
                    state.fileOffsets[key] = legacyOffset
                    state.fileOffsets.removeValue(forKey: file.path)
                    stateChanged = true
                }
                let startOffset: Int64
                if let knownOffset {
                    startOffset = min(max(0, knownOffset), size)
                    if knownOffset > size { fullyRead = false }
                } else if file.isArchived,
                          state.sessionCumulativeTokens[sessionID(file)] == nil {
                    // A short session can be created and archived entirely
                    // between two polls. No cumulative state means it has not
                    // been observed before, so read it from the beginning.
                    startOffset = 0
                } else if file.modifiedAt >= previousUpdate && !file.isArchived {
                    startOffset = 0
                } else {
                    // Existing cumulative state identifies a pre-stable-key
                    // move. Baseline its unknown archived path at EOF instead
                    // of risking historical token double-counting.
                    startOffset = size
                }
                guard startOffset < size else {
                    if knownOffset != size { stateChanged = true }
                    state.fileOffsets[key] = size
                    continue
                }
                let result = appendedUsage(
                    file: file.url,
                    from: startOffset,
                    previousCumulative: state.sessionCumulativeTokens[sessionID(file)],
                    importedTurn: state.importedTurns?[sessionID(file)] ?? false,
                    pendingCompaction: state.pendingCompactionUsage?[sessionID(file)],
                    observedCompactions: Set(state.observedCompactionRequests?.keys.map { $0 } ?? []),
                    receipt: state.nativeReceipts?[sessionID(file)] ?? NativeUsageReceipt(),
                    auditAccount: account,
                    auditNow: now,
                    minimumCountedAt: knownOffset == nil && startOffset == 0
                        ? newSessionWatermark(file: file, previousUpdate: previousUpdate)
                        : nil
                )
                state.importedTurns = state.importedTurns ?? [:]
                state.importedTurns?[sessionID(file)] = result.importedTurn
                state.pendingCompactionUsage = state.pendingCompactionUsage ?? [:]
                state.pendingCompactionUsage?[sessionID(file)] = result.pendingCompaction
                state.nativeReceipts = state.nativeReceipts ?? [:]
                state.nativeReceipts?[sessionID(file)] = result.receipt
                if !result.consumedCompactions.isEmpty {
                    state.observedCompactionRequests = (state.observedCompactionRequests ?? [:]).merging(result.consumedCompactions) { old, _ in old }
                }
                for e in result.events where e.isCompaction {
                    if let key = e.audit.eventKey {
                        state.observedCompactionRequests = state.observedCompactionRequests ?? [:]
                        state.observedCompactionRequests?[key] = utcDayString(now)
                    }
                }
                candidates.append(contentsOf: result.events)
                observations.append(contentsOf: result.audit)
                state.fileOffsets[key] = result.nextOffset
                if result.nextOffset < size || !result.coverageComplete { fullyRead = false }
                stateChanged = true
                if let cumulative = result.cumulative {
                    state.sessionCumulativeTokens[sessionID(file)] = cumulative
                }
            }
            if !candidates.isEmpty {
                var recent = (state.recentEvents ?? []).compactMap { stored -> (Date, Int, Bool)? in
                    guard let timestamp = isoDate(stored.timestamp), stored.tokens > 0 else { return nil }
                    return (timestamp, stored.tokens, stored.confirmed)
                }
                for candidate in candidates.sorted(by: { $0.timestamp < $1.timestamp }) {
                    let timestampIsPlausible = candidate.timestamp <= now.addingTimeInterval(5 * 60)
                    let confirmed: Bool
                    if timestampIsPlausible {
                        let cutoff = candidate.timestamp.addingTimeInterval(-Self.recentWindow)
                        recent.removeAll { $0.0 < cutoff }
                        confirmed = candidate.structurallyValid
                        recent.append((candidate.timestamp, candidate.tokens, confirmed))
                    } else {
                        // A far-future row is auditable pending usage, but it
                        // must not advance or prune the real rolling window.
                        confirmed = false
                    }
                    if !confirmed || (candidate.timestamp > now && utcDayString(candidate.timestamp) != utcDay) { fullyRead = false }
                    var observation = candidate.audit
                    observation.kind = confirmed ? "increment" : "pending"
                    observation.reason = !timestampIsPlausible ? "future_timestamp" : !candidate.structurallyValid ? "invalid_event" : "confirmed"
                    observation.values["counted"] = confirmed && (dayString(candidate.timestamp) == day || utcDayString(candidate.timestamp) == utcDay) ? candidate.tokens : 0
                    observations.append(observation)
                    if confirmed { state.utcDailyLedger?.record(candidate.tokens, at: candidate.timestamp, now: now) }
                    if dayString(candidate.timestamp) == day {
                        if confirmed {
                            state.tokens += candidate.tokens
                        } else {
                            state.pendingTokens = (state.pendingTokens ?? 0) + candidate.tokens
                            state.anomalyCount = (state.anomalyCount ?? 0) + 1
                        }
                    }
                    if confirmed, utcDayString(candidate.timestamp) == utcDay {
                        state.utcTokens = (state.utcTokens ?? 0) + candidate.tokens
                    }
                }
                let finalCutoff = now.addingTimeInterval(-Self.recentWindow)
                state.recentEvents = recent.filter { $0.0 >= finalCutoff }.map {
                    RecentTokenEvent(timestamp: isoString($0.0), tokens: $0.1, confirmed: $0.2)
                }
            }
        }

        let finalCutoff = now.addingTimeInterval(-Self.recentWindow)
        let latestAllowed = now.addingTimeInterval(5 * 60)
        let prunedRecent = (state.recentEvents ?? []).filter {
            guard let timestamp = isoDate($0.timestamp) else { return false }
            return timestamp >= finalCutoff && timestamp <= latestAllowed
        }
        if prunedRecent.count != (state.recentEvents ?? []).count {
            state.recentEvents = prunedRecent
            stateChanged = true
        }

        let activeKeys = Set(files.map(\.stableKey))
        let activeSessionIDs = Set(files.map(sessionID))
        let previousOffsetCount = state.fileOffsets.count
        let previousSessionCount = state.sessionCumulativeTokens.count
        if sessionFileIndex.enumerationComplete {
            state.fileOffsets = state.fileOffsets.filter { activeKeys.contains($0.key) }
            state.sessionCumulativeTokens = state.sessionCumulativeTokens.filter { activeSessionIDs.contains($0.key) }
            state.importedTurns = state.importedTurns?.filter { activeSessionIDs.contains($0.key) }
            state.pendingCompactionUsage = state.pendingCompactionUsage?.filter { activeSessionIDs.contains($0.key) }
            state.nativeReceipts = state.nativeReceipts?.filter { activeSessionIDs.contains($0.key) }
        }
        state.observedCompactionRequests = state.observedCompactionRequests?.filter { $0.value >= utcDayString(now.addingTimeInterval(-2 * 86400)) }
        if state.fileOffsets.count != previousOffsetCount || state.sessionCumulativeTokens.count != previousSessionCount {
            stateChanged = true
        }
        if !fullyRead && state.utcDailyLedger?.interrupted != true { stateChanged = true }
        if fullyRead && state.utcDailyLedger?.interrupted == true { stateChanged = true }
        if fullyRead && state.utcDailyLedger?.throughAt != now { stateChanged = true }
        state.utcDailyLedger?.finish(now: now, fullyRead: fullyRead)
        let collectedAt = isoString(now)
        if audit.append(observations, now: now), needsAuditBaseline { state.auditVersion = 1; stateChanged = true }
        if stateChanged {
            state.updatedAt = collectedAt
            saveState(state)
        }
        return TodayLiveUsageReport(
            day: day,
            tokens: state.tokens,
            utcDay: state.utcBaselineComplete == true ? utcDay : nil,
            utcTokens: state.utcBaselineComplete == true ? (state.utcTokens ?? 0) : nil,
            updatedAt: collectedAt,
            counterVersion: state.reportCounterVersion ?? 2,
            validationVersion: state.eventValidationVersion ?? 4,
            recent30MinuteTokens: prunedRecent.reduce(0) { $1.confirmed ? $0 + $1.tokens : $0 },
            pendingTokens: state.pendingTokens ?? 0,
            anomalyCount: state.anomalyCount ?? 0,
            utcDailyUsage: state.utcDailyLedger?.reports(now: now)
        )
    }

    private func recentJSONLFiles(
        sessionFileIndex: CodexSessionFileIndex,
        unreadSince: Date? = nil,
        now: Date
    ) -> [CodexSessionFileIndex.Entry] {
        let startOfDay = Calendar(identifier: .gregorian).dateComponents(in: timeZone, from: now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let localCutoff = calendar.date(from: DateComponents(
            year: startOfDay.year,
            month: startOfDay.month,
            day: startOfDay.day
        )) ?? now.addingTimeInterval(-86_400)
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let utcCutoff = utcCalendar.startOfDay(for: now)
        let currentCutoff = min(localCutoff, utcCutoff)
        let cutoff = max(UTCDailyUsageLedger.cutoff(now), min(currentCutoff, unreadSince ?? currentCutoff))
        return sessionFileIndex.uniqueFiles(modifiedSince: cutoff)
    }

    private func repairCompactionUsage(_ state: inout State, files: [CodexSessionFileIndex.Entry], audit: TokenCollectionAudit, account: String?, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-2 * 86400)
        var duplicates = Set<String>(), counted = Set<String>()
        let journals = (try? FileManager.default.contentsOfDirectory(at: audit.root, includingPropertiesForKeys: nil)) ?? []
        for journal in journals where journal.pathExtension == "jsonl" && journal.lastPathComponent.prefix(10) >= utcDayString(cutoff) {
            guard let data = try? Data(contentsOf: journal) else { return false }
            for line in data.split(separator: 10) {
                guard let r = try? JSONDecoder().decode(TokenCollectionAudit.Record.self, from: Data(line)), r.source.hasPrefix("native_"), r.account == account else { continue }
                if r.kind == "increment", (r.values["counted"] ?? 0) > 0, let key = r.eventKey { counted.insert(key) }
                if r.reason == "duplicate", r.values["delta"] == 0, let key = r.key, let stamp = r.eventAt { duplicates.insert(key + "|" + stamp) }
            }
        }
        var recovered: [CandidateEvent] = []
        for file in files where !duplicates.isEmpty {
            let result = appendedUsage(file: file.url, from: 0, previousCumulative: nil, auditAccount: account, auditNow: now)
            if result.nextOffset < file.size { return false }
            for e in result.events where e.isCompaction && e.structurallyValid && e.timestamp >= cutoff && e.timestamp <= now {
                guard let key = e.audit.eventKey, !counted.contains(key),
                      !counted.contains(e.alternateEventKey ?? ""),
                      duplicates.contains((e.audit.key ?? "") + "|" + (e.audit.eventAt ?? "")) else { continue }
                counted.insert(key); recovered.append(e)
            }
        }
        if !recovered.isEmpty {
            let backup = stateURL.appendingPathExtension("before-compaction-repair")
            do {
                if !FileManager.default.fileExists(atPath: backup.path) {
                    try Data(contentsOf: stateURL).write(to: backup, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                }
            } catch { return false }
        }
        let records = recovered.map { e -> TokenCollectionAudit.Record in
            var r = e.audit; r.kind = "increment"; r.reason = "confirmed"; r.values["counted"] = e.tokens; return r
        }
        guard audit.append(records, now: now) else { return false }
        for e in recovered {
            if let key = e.audit.eventKey {
                state.observedCompactionRequests = state.observedCompactionRequests ?? [:]
                state.observedCompactionRequests?[key] = utcDayString(now)
            }
            if dayString(e.timestamp) == state.day { state.tokens += e.tokens }
            if utcDayString(e.timestamp) == state.utcDay { state.utcTokens = (state.utcTokens ?? 0) + e.tokens }
            state.utcDailyLedger?.record(e.tokens, at: e.timestamp, now: now)
            if e.timestamp >= now.addingTimeInterval(-Self.recentWindow) {
                state.recentEvents = (state.recentEvents ?? []) + [RecentTokenEvent(timestamp: isoString(e.timestamp), tokens: e.tokens, confirmed: true)]
            }
        }
        state.repairedCompactionReceipts = true
        return true
    }

    // One-time repair of 1.2.145's mixed-counter quarantine, verified against original local rows.
    private func repairMixedCounters(_ state: inout State, files: [CodexSessionFileIndex.Entry], audit: TokenCollectionAudit, account: String?, now: Date) -> Bool {
        let days = Set([utcDayString(now), utcDayString(now.addingTimeInterval(-86400))])
        var records: [TokenCollectionAudit.Record] = []
        for day in days {
            let file = audit.root.appendingPathComponent(day + ".jsonl")
            if FileManager.default.fileExists(atPath: file.path) {
                guard let data = try? Data(contentsOf: file) else { return false }
                records += data.split(separator: 10).compactMap { try? JSONDecoder().decode(TokenCollectionAudit.Record.self, from: Data($0)) }
            }
        }
        let wrong = records.filter { $0.account == account && $0.version == "1.2.145" && $0.source.hasPrefix("native_") && $0.kind == "pending" && $0.reason == "invalid_event" }
        let pending = Dictionary(wrong.compactMap { r in r.eventKey.map { ($0, r) } }, uniquingKeysWith: { first, _ in first })
        let confirmed = records.filter { $0.account == account && $0.source.hasPrefix("native_") && $0.kind == "increment" }
        let confirmedKeys = Set(confirmed.compactMap(\.eventKey))
        var corrected = state, recovered: [CandidateEvent] = [], removed = Set<String>()
        for file in files {
            guard let offset = state.fileOffsets[file.stableKey], offset > 0 else { continue }
            let result = appendedUsage(file: file.url, from: 0, previousCumulative: nil, auditAccount: account, auditNow: now, through: offset)
            guard result.nextOffset == offset else { return false }
            if !result.alternateKeys.isEmpty, let n = result.cumulative {
                corrected.sessionCumulativeTokens[sessionID(file)] = n
            }
            removed.formUnion(result.alternateKeys.filter { pending[$0] != nil })
            recovered += result.events.filter { e in
                guard e.structurallyValid, e.timestamp <= now, let key = e.audit.eventKey, pending[key] != nil else { return false }
                return e.alternateEventKey.map { !confirmedKeys.contains($0) } ?? true
            }
        }
        var observations: [TokenCollectionAudit.Record] = []
        for e in recovered.sorted(by: { $0.timestamp < $1.timestamp }) {
            let key = e.audit.eventKey!
            guard !removed.contains(key), dayString(e.timestamp) == state.day else { continue }
            removed.insert(key)
            corrected.tokens += e.tokens
            if utcDayString(e.timestamp) == state.utcDay { corrected.utcTokens = (corrected.utcTokens ?? 0) + e.tokens }
            corrected.utcDailyLedger?.record(e.tokens, at: e.timestamp, now: now)
            corrected.recentEvents = (corrected.recentEvents ?? []) + [RecentTokenEvent(timestamp: isoString(e.timestamp), tokens: e.tokens, confirmed: true)]
            var r = e.audit; r.kind = "increment"; r.reason = "confirmed"; r.values["counted"] = e.tokens
            r.eventKey = TokenCollectionAudit.hash("mixed-counter-repair|" + key); observations.append(r)
        }
        let cleared = removed.compactMap { pending[$0] }.filter { $0.eventAt.flatMap(isoDate).map(dayString) == state.day }
        corrected.pendingTokens = max(0, (corrected.pendingTokens ?? 0) - cleared.reduce(0) { $0 + ($1.values["delta"] ?? 0) })
        corrected.anomalyCount = max(0, (corrected.anomalyCount ?? 0) - cleared.count)
        if !removed.isEmpty {
            let backup = stateURL.appendingPathExtension("before-mixed-counter-repair")
            if !FileManager.default.fileExists(atPath: backup.path) {
                do {
                    try Data(contentsOf: stateURL).write(to: backup, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                } catch { return false }
            }
        }
        guard audit.append(observations, now: now) else { return false }
        corrected.repairedMixedCounters = true
        state = corrected
        return true
    }

    // Revalidate only previously rate-limited rows, never trust an audit delta as
    // spending by itself. The state marker and counters are saved atomically;
    // deterministic repair audit keys make an audit-before-state retry harmless.
    private func repairRateLimitedUsage(_ state: inout State, files: [CodexSessionFileIndex.Entry], audit: TokenCollectionAudit, account: String?, now: Date) -> Bool {
        var records: [TokenCollectionAudit.Record] = []
        for day in Set([utcDayString(now), utcDayString(now.addingTimeInterval(-86400))]) {
            let file = audit.root.appendingPathComponent(day + ".jsonl")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            guard let data = try? Data(contentsOf: file) else { return false }
            records += data.split(separator: 10).compactMap { try? JSONDecoder().decode(TokenCollectionAudit.Record.self, from: Data($0)) }
        }
        let pending = Dictionary(records.filter { r in
            guard r.account == account, r.source.hasPrefix("native_"), r.kind == "pending", r.reason == "rate_limit",
                  let stamp = r.eventAt.flatMap(isoDate) else { return false }
            return dayString(stamp) == state.day || utcDayString(stamp) == state.utcDay
        }.compactMap { r in r.eventKey.map { ($0, r) } }, uniquingKeysWith: { first, _ in first })
        let confirmed = Set(records.filter { $0.account == account && $0.source.hasPrefix("native_") && $0.kind == "increment" }.compactMap(\.eventKey))
        let threadKeys = Set(pending.values.compactMap(\.key))
        var corrected = state, recovered = Set<String>(), observations: [TokenCollectionAudit.Record] = []
        for file in files where threadKeys.contains(TokenCollectionAudit.hash(sessionID(file))) {
            guard let offset = state.fileOffsets[file.stableKey] ?? state.fileOffsets[file.path], offset > 0 else { continue }
            let result = appendedUsage(file: file.url, from: 0, previousCumulative: nil, auditAccount: account, auditNow: now, through: offset)
            guard result.nextOffset == offset else { return false }
            for event in result.events {
                guard event.structurallyValid, event.timestamp <= now,
                      let key = event.audit.eventKey, let old = pending[key], !confirmed.contains(key),
                      !confirmed.contains(TokenCollectionAudit.hash("mixed-counter-repair|" + key)),
                      event.alternateEventKey.map({ !confirmed.contains($0) }) ?? true,
                      recovered.insert(key).inserted else { continue }
                if dayString(event.timestamp) == state.day {
                    corrected.tokens += event.tokens
                    corrected.pendingTokens = max(0, (corrected.pendingTokens ?? 0) - (old.values["delta"] ?? 0))
                    corrected.anomalyCount = max(0, (corrected.anomalyCount ?? 0) - 1)
                }
                if utcDayString(event.timestamp) == state.utcDay { corrected.utcTokens = (corrected.utcTokens ?? 0) + event.tokens }
                corrected.utcDailyLedger?.record(event.tokens, at: event.timestamp, now: now)
                if event.timestamp >= now.addingTimeInterval(-Self.recentWindow) {
                    corrected.recentEvents = (corrected.recentEvents ?? []) + [.init(timestamp: isoString(event.timestamp), tokens: event.tokens, confirmed: true)]
                }
                var r = event.audit
                r.kind = "increment"; r.reason = "confirmed"; r.values["counted"] = event.tokens
                r.eventKey = TokenCollectionAudit.hash("rate-limit-repair|" + key)
                observations.append(r)
            }
        }
        if !recovered.isEmpty {
            let backup = stateURL.appendingPathExtension("before-rate-limit-repair")
            if !FileManager.default.fileExists(atPath: backup.path) {
                do {
                    try Data(contentsOf: stateURL).write(to: backup, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
                }
                catch { return false }
            }
        }
        guard audit.append(observations, now: now) else { return false }
        corrected.repairedRateLimits = true
        corrected.eventValidationVersion = 6
        state = corrected
        return true
    }

    private func appendedUsage(
        file: URL,
        from offset: Int64,
        previousCumulative: Int?,
        importedTurn: Bool = false,
        pendingCompaction: CandidateEvent? = nil,
        observedCompactions: Set<String> = [],
        receipt: NativeUsageReceipt = NativeUsageReceipt(),
        auditAccount: String? = nil,
        auditNow: Date = Date(),
        minimumCountedAt: Date? = nil,
        through: Int64? = nil
    ) -> AppendedUsageResult {
        var receipt = receipt
        guard let handle = try? FileHandle(forReadingFrom: file) else {
            return AppendedUsageResult(events: [], nextOffset: offset, cumulative: previousCumulative, importedTurn: importedTurn,
                audit: [.init(source: "native_unknown", kind: "failure", reason: "read_failed", key: TokenCollectionAudit.hash(sessionID(file)), now: auditNow)], receipt: receipt)
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data: Data
            if let through { data = try handle.read(upToCount: Int(max(0, through - offset))) ?? Data() }
            else { data = try handle.readToEnd() ?? Data() }
            guard let lastNewline = data.lastIndex(of: 0x0A) else {
                return AppendedUsageResult(events: [], nextOffset: offset, cumulative: previousCumulative, importedTurn: importedTurn, pendingCompaction: pendingCompaction, receipt: receipt)
            }
            let complete = data.prefix(through: lastNewline)
            var cumulative = previousCumulative
            var importedTurn = importedTurn
            var pendingCompaction = pendingCompaction
            var observedCompactions = observedCompactions
            var consumedCompactions: [String: String] = [:]
            var candidates: [CandidateEvent] = []
            var observations: [TokenCollectionAudit.Record] = []
            let auditKey = TokenCollectionAudit.hash(sessionID(file))
            let source = nativeSource(file)
            let inheritedBoundary = inheritedUsageBoundary(file: file)
            var lineOffset = offset
            var alternateKeys = Set<String>()
            var alternateEventKey: String?
            var coverageComplete = true
            for rawLine in complete.split(separator: 0x0A) {
                lineOffset += Int64(rawLine.count + 1)
                let line = Data(rawLine)
                let usageLine = line.range(of: Data("\"token_count\"".utf8)) != nil
                    || line.range(of: Data("\"token_usage_record\"".utf8)) != nil
                guard usageLine
                    || line.range(of: Data("\"task_started\"".utf8)) != nil
                    || line.range(of: Data("\"task_complete\"".utf8)) != nil
                    || line.range(of: Data("\"turn_aborted\"".utf8)) != nil
                    || line.range(of: Data("\"compacted\"".utf8)) != nil else { continue }
                guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let payload = event["payload"] as? [String: Any] else {
                    if usageLine { coverageComplete = false }
                    continue
                }
                let isInheritedUsage: Bool
                if let firstOwnedOrdinal = inheritedBoundary?.firstOwnedOrdinal,
                   let ordinal = nonnegativeInteger(event["ordinal"]) {
                    isInheritedUsage = ordinal < firstOwnedOrdinal
                } else if let createdAt = inheritedBoundary?.createdAt, let stamp = date(event["timestamp"]) {
                    isInheritedUsage = stamp < createdAt
                } else {
                    isInheritedUsage = false
                }
                if payload["type"] as? String == "task_started" {
                    pendingCompaction = nil
                    importedTurn = (payload["turn_id"] as? String)?.hasPrefix("external-import-") == true
                    receipt.startTurn(!isInheritedUsage && !importedTurn ? payload["turn_id"] as? String : nil)
                    continue
                }
                if ["task_complete", "turn_aborted"].contains(payload["type"] as? String ?? "") {
                    pendingCompaction = nil
                    importedTurn = false
                    receipt.invalidate()
                    continue
                }
                if event["type"] as? String == "token_usage_record" {
                    if !isInheritedUsage, !importedTurn, let owner = inheritedBoundary?.leafID {
                        receipt.observe(payload, canonicalThreadID: owner)
                    } else { receipt.invalidate() }
                    // Copied request receipts retain the parent's identity.
                    // Never use them to authenticate spending in this rollout.
                    let owner = inheritedBoundary?.leafID ?? sessionID(file)
                    guard !isInheritedUsage,
                          (payload["thread_id"] as? String).map({ $0.lowercased() == owner.lowercased() }) ?? true else {
                        pendingCompaction = nil
                        alternateEventKey = nil
                        continue
                    }
                    // This cumulative counter differs from token_count on some official clients.
                    if let total = usageSample(payload["thread_token_usage"])?.totalTokens,
                       let stamp = date(event["timestamp"]) {
                        alternateEventKey = TokenCollectionAudit.hash("native|\(auditKey)|\(total)|\(isoString(stamp))")
                        alternateKeys.insert(alternateEventKey!)
                    }
                    pendingCompaction = nil
                    if !importedTurn, let request = payload["response_id"] as? String, !request.isEmpty,
                       let usage = usageSample(payload["usage"]), usage.componentsPresent, usageIsValid(usage),
                       let stamp = date(event["timestamp"]), minimumCountedAt.map({ stamp >= $0 }) ?? true {
                        var r = TokenCollectionAudit.Record(source: source, kind: "excluded", reason: "confirmed", key: auditKey, account: auditAccount, eventAt: isoString(stamp), values: ["delta": usage.totalTokens], now: auditNow)
                        r.eventKey = TokenCollectionAudit.hash("native-compaction|\(auditKey)|\(request)")
                        pendingCompaction = CandidateEvent(timestamp: stamp, tokens: usage.totalTokens, structurallyValid: usage.totalTokens <= Self.overflowMaximumSingleEventTokens, audit: r, alternateEventKey: alternateEventKey, responseID: request)
                        if let input = usage.inputTokens, let output = usage.outputTokens {
                            pendingCompaction?.compactionUsage = ["input_tokens": input, "output_tokens": output,
                                "cached_input_tokens": usage.cachedInputTokens ?? 0, "reasoning_output_tokens": usage.reasoningOutputTokens ?? 0,
                                "cache_write_input_tokens": usage.cacheWriteInputTokens ?? 0, "total_tokens": usage.totalTokens]
                        }
                    }
                    continue
                }
                if event["type"] as? String == "compacted" {
                    receipt.invalidate()
                    if let stamp = date(event["timestamp"]), let request = pendingCompaction,
                       (payload["compaction_response_id"] as? String).map({ $0 == request.responseID }) ?? true,
                       stamp >= request.timestamp, stamp.timeIntervalSince(request.timestamp) <= 5 {
                        pendingCompaction?.timestamp = stamp
                        pendingCompaction?.audit.eventAt = isoString(stamp)
                        pendingCompaction?.isCompaction = true
                    } else { pendingCompaction = nil }
                    continue
                }
                guard payload["type"] as? String == "token_count" else { continue }
                guard let info = payload["info"] as? [String: Any],
                      let totalUsage = usageSample(info["total_token_usage"]),
                      let timestamp = date(event["timestamp"]) else {
                    _ = receipt.consume(current: nil)
                    continue
                }
                let current = totalUsage.totalTokens
                let lastUsage = usageSample(info["last_token_usage"])
                let candidateTokens: Int
                var cumulativeConsistent = true
                if let cumulative {
                    if current >= cumulative {
                        candidateTokens = current - cumulative
                    } else {
                        candidateTokens = lastUsage?.totalTokens ?? current
                        cumulativeConsistent = false
                    }
                } else {
                    candidateTokens = lastUsage?.totalTokens ?? current
                }
                let exactCompactionDelta = receipt.matchesDelta(current: info["total_token_usage"] as? [String: Any], usage: pendingCompaction?.compactionUsage)
                let receiptVerified = receipt.consume(current: info["total_token_usage"] as? [String: Any], expectedDelta: candidateTokens)
                var firstCompactionEcho = false
                var repeatedCompactionEcho = false
                if !importedTurn, !isInheritedUsage, let request = pendingCompaction,
                   request.isCompaction, timestamp >= request.timestamp,
                   timestamp.timeIntervalSince(request.timestamp) <= 5,
                   let key = request.audit.eventKey {
                    firstCompactionEcho = observedCompactions.insert(key).inserted
                    repeatedCompactionEcho = !firstCompactionEcho && exactCompactionDelta
                    consumedCompactions[key] = utcDayString(timestamp)
                }
                // Compression is billed separately on clients whose legacy total stays unchanged.
                if candidateTokens == 0, !importedTurn, !isInheritedUsage, let request = pendingCompaction,
                   request.isCompaction, timestamp >= request.timestamp,
                   timestamp.timeIntervalSince(request.timestamp) <= 5,
                   firstCompactionEcho {
                    var compact = request
                    compact.timestamp = timestamp
                    compact.audit.eventAt = isoString(timestamp)
                    compact.audit.values["previous"] = current
                    compact.audit.values["cumulative"] = current
                    candidates.append(compact)
                }
                pendingCompaction = nil
                var values = ["cumulative": current, "delta": candidateTokens, "offset": Int(lineOffset)]
                if let cumulative { values["previous"] = cumulative }
                for (k, v) in [("input", totalUsage.inputTokens), ("cached", totalUsage.cachedInputTokens), ("output", totalUsage.outputTokens), ("reasoning", totalUsage.reasoningOutputTokens), ("cacheWrite", totalUsage.cacheWriteInputTokens)] { if let v { values[k] = v } }
                let eventAt = isoString(timestamp)
                var observation = TokenCollectionAudit.Record(source: source, kind: "excluded", reason: "duplicate", key: auditKey, account: auditAccount, eventAt: eventAt, values: values, now: auditNow)
                observation.eventKey = TokenCollectionAudit.hash("native|\(auditKey)|\(current)|\(eventAt)")
                cumulative = current
                // Imported history is a cumulative baseline, never fresh inference.
                guard !importedTurn else { observation.reason = "external_import"; observations.append(observation); continue }
                guard !isInheritedUsage else { observation.reason = "copied_history"; observations.append(observation); continue }
                guard !repeatedCompactionEcho else { observations.append(observation); continue }
                guard candidateTokens > 0 else { observations.append(observation); continue }
                // A newly discovered fork can contain a byte-for-byte copy of
                // earlier token rows. They establish the cumulative baseline
                // but do not become new work on this device/day.
                if let minimumCountedAt, timestamp < minimumCountedAt { observation.reason = "copied_history"; observations.append(observation); continue }
                let lastMatchesDelta = lastUsage.map { $0.totalTokens == candidateTokens } ?? true
                let componentFallback = totalUsage.hasComponentMismatch || (lastUsage?.hasComponentMismatch == true)
                if componentFallback {
                    observation.values["component_fallback"] = 1
                }
                let valid = cumulativeConsistent
                    && candidateTokens <= Self.overflowMaximumSingleEventTokens
                    && usageIsValid(totalUsage)
                    && (lastUsage.map(usageIsValid) ?? true)
                    && (lastMatchesDelta || receiptVerified)
                candidates.append(CandidateEvent(
                    timestamp: timestamp,
                    tokens: candidateTokens,
                    structurallyValid: valid,
                    audit: observation,
                    alternateEventKey: alternateEventKey
                ))
            }
            return AppendedUsageResult(
                events: candidates,
                nextOffset: offset + Int64(complete.count),
                cumulative: cumulative,
                importedTurn: importedTurn,
                audit: observations,
                alternateKeys: alternateKeys,
                pendingCompaction: pendingCompaction,
                receipt: receipt,
                consumedCompactions: consumedCompactions,
                coverageComplete: coverageComplete
            )
        } catch {
            return AppendedUsageResult(events: [], nextOffset: offset, cumulative: previousCumulative, importedTurn: importedTurn,
                audit: [.init(source: "native_unknown", kind: "failure", reason: "read_failed", key: TokenCollectionAudit.hash(sessionID(file)), account: auditAccount, now: auditNow)], receipt: receipt)
        }
    }

    private func nativeSource(_ file: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return "native_unknown" }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64 * 1024), let first = data.split(separator: 10).first,
              let row = try? JSONSerialization.jsonObject(with: Data(first)) as? [String: Any],
              let payload = row["payload"] as? [String: Any] else { return "native_unknown" }
        if let source = payload["source"] as? [String: Any], source["subagent"] != nil || source["subAgent"] != nil { return "native_subagent" }
        return ["cli", "vscode", "exec", "appServer", "desktop"].contains(payload["source"] as? String ?? "") ? "native_user" : "native_unknown"
    }

    private func usageSample(_ value: Any?) -> UsageSample? {
        guard let raw = value as? [String: Any] else { return nil }
        let input = nonnegativeInteger(raw["input_tokens"])
        let cached = nonnegativeInteger(raw["cached_input_tokens"])
        let cacheWrite = nonnegativeInteger(raw["cache_write_input_tokens"])
        let output = nonnegativeInteger(raw["output_tokens"])
        let reasoning = nonnegativeInteger(raw["reasoning_output_tokens"])
        let explicitTotal = nonnegativeInteger(raw["total_tokens"])
        let total: Int
        if let explicitTotal, explicitTotal > 0 {
            total = explicitTotal
        } else if raw["total_tokens"] == nil, let derived = ((input ?? 0) + (output ?? 0)) as Int?, derived > 0 {
            total = derived
        } else {
            return nil
        }
        let componentKeys = [
            "input_tokens", "cached_input_tokens", "cache_write_input_tokens",
            "output_tokens", "reasoning_output_tokens",
        ]
        let componentsPresent = componentKeys.contains { raw[$0] != nil }
        let componentsValid = componentKeys.allSatisfy { raw[$0] == nil || nonnegativeInteger(raw[$0]) != nil }
        var hasMismatch = false
        if componentsPresent && componentsValid {
            if let input, let output {
                let isZeroComponentScalar = input == 0 && output == 0 && total > 0
                    && (cached ?? 0) == 0 && (cacheWrite ?? 0) == 0 && (reasoning ?? 0) == 0
                if !isZeroComponentScalar {
                    if input > total || output > total || input + output != total {
                        hasMismatch = true
                    } else if let cached, cached > input {
                        hasMismatch = true
                    } else if let cacheWrite, cacheWrite > input {
                        hasMismatch = true
                    } else if let reasoning, reasoning > output {
                        hasMismatch = true
                    }
                }
            } else {
                hasMismatch = true
            }
        }
        return UsageSample(
            inputTokens: input,
            cachedInputTokens: cached,
            cacheWriteInputTokens: cacheWrite,
            outputTokens: output,
            reasoningOutputTokens: reasoning,
            totalTokens: total,
            componentsPresent: componentsPresent,
            componentsValid: componentsValid,
            hasComponentMismatch: hasMismatch
        )
    }

    private func usageIsValid(_ usage: UsageSample) -> Bool {
        // Gentle fallback: keep non-negative type/overflow checks, but never discard a turn
        // solely because component fields are incomplete or do not strictly sum to total_tokens.
        guard usage.componentsValid else { return false }
        return usage.totalTokens > 0 && usage.totalTokens <= 9_007_199_254_740_991
    }

    private func newSessionWatermark(file: CodexSessionFileIndex.Entry, previousUpdate: Date) -> Date {
        if let createdAt = inheritedUsageBoundary(file: file.url)?.createdAt {
            return max(previousUpdate.addingTimeInterval(-5), createdAt)
        }
        let filenameStartedAt = CodexSessionFileCounter().timestampFromFilename(file.url.lastPathComponent)
        let lowerBound = max(previousUpdate, filenameStartedAt ?? previousUpdate)
        return lowerBound.addingTimeInterval(-5)
    }

    private struct InheritedUsageBoundary {
        var leafID: String
        var firstOwnedOrdinal: Int?
        var createdAt: Date?
    }

    /// Read only the canonical first metadata row. Embedded ancestor metadata
    /// must never replace the leaf identity, and parent files need not exist.
    private func inheritedUsageBoundary(file: URL) -> InheritedUsageBoundary? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var data = Data()
        while data.count < 4 * 1024 * 1024 {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
            data.append(chunk)
            if chunk.contains(10) { break }
        }
        guard let newline = data.firstIndex(of: 10),
              let row = try? JSONSerialization.jsonObject(with: data.prefix(upTo: newline)) as? [String: Any],
              row["type"] as? String == "session_meta", let payload = row["payload"] as? [String: Any],
              let id = payload["id"] as? String, id.lowercased() == sessionID(file).lowercased() else { return nil }
        let isFork = (payload["forked_from_id"] as? String).map { !$0.isEmpty && $0.lowercased() != id.lowercased() } ?? false
        return InheritedUsageBoundary(
            leafID: id,
            // This ordinal is explicitly defined as the first child-owned row.
            // forked_from_ordinal_exclusive refers to the logical parent instead.
            firstOwnedOrdinal: nonnegativeInteger(payload["subagent_history_start_ordinal"]),
            createdAt: isFork ? date(payload["timestamp"]) : nil
        )
    }

    private func nonnegativeInteger(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0,
                  number.doubleValue <= 9_007_199_254_740_991,
                  number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
            return number.intValue
        }
        if let text = value as? String, let result = Int(text), result >= 0,
           result <= 9_007_199_254_740_991 { return result }
        return nil
    }

    private func positiveInteger(_ value: Any?) -> Int? {
        guard let result = nonnegativeInteger(value), result > 0 else { return nil }
        return result
    }

    private func loadState() -> State? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    private func saveState(_ state: State) {
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        do { try data.write(to: stateURL, options: [.atomic]) }
        catch { TokenCollectionAudit(root: stateURL.deletingLastPathComponent().appendingPathComponent("token-audit")).append([.init(source: "collector", kind: "failure", reason: "state_write_failed")]) }
    }

    private func sessionID(_ url: URL) -> String {
        let name = url.deletingPathExtension().lastPathComponent
        let pattern = #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
        return name.range(of: pattern, options: .regularExpression).map { String(name[$0]) } ?? name
    }

    private func sessionID(_ file: CodexSessionFileIndex.Entry) -> String {
        sessionID(file.url)
    }

    private func date(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        return SharedDateFormatters.shared.iso8601Date(from: text)
    }

    private func isoDate(_ value: String) -> Date? {
        date(value)
    }

    private func isoString(_ date: Date) -> String {
        SharedDateFormatters.shared.iso8601Fractional.string(from: date)
    }

    private func dayString(_ date: Date) -> String {
        // The shared formatter covers the default collector configuration; custom
        // timezones keep the per-call behavior.
        guard timeZone.identifier != "Asia/Shanghai" else {
            return SharedDateFormatters.shared.shanghaiDay.string(from: date)
        }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_CA")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private func utcDayString(_ date: Date) -> String {
        SharedDateFormatters.shared.utcDay.string(from: date)
    }
}
