import CryptoKit
import Foundation

// Read only recorded turn/message metadata, never context-size snapshots or credentials.
enum CodingCLITokenUsage {
    private struct GeminiRecord: Decodable {
        struct Tokens: Decodable {
            let input, output, cached, thoughts, tool, total: Int?
        }

        struct Update: Decodable {
            let messages: [GeminiRecord]?
        }

        let sessionId, id, type, timestamp: String?
        let tokens: Tokens?
        let messages: [GeminiRecord]?
        let update: Update?

        enum CodingKeys: String, CodingKey {
            case sessionId, id, type, timestamp, tokens, messages
            case update = "$set"
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            sessionId = try? fields.decode(String.self, forKey: .sessionId)
            id = try? fields.decode(String.self, forKey: .id)
            type = try? fields.decode(String.self, forKey: .type)
            timestamp = try? fields.decode(String.self, forKey: .timestamp)
            tokens = try? fields.decode(Tokens.self, forKey: .tokens)
            messages = try? fields.decode([GeminiRecord].self, forKey: .messages)
            update = try? fields.decode(Update.self, forKey: .update)
        }
    }

    private struct GrokRecord: Decodable {
        struct Params: Decodable {
            struct Meta: Decodable {
                let eventId: String?
                let agentTimestampMs: Double?
            }

            struct Update: Decodable {
                let sessionUpdate: String
                let usage: Usage?
            }

            let sessionId: String?
            let update: Update
            let meta: Meta?

            enum CodingKeys: String, CodingKey {
                case sessionId, update
                case meta = "_meta"
            }
        }

        struct Usage: Decodable {
            let inputTokens, outputTokens, cachedReadTokens, cacheCreationTokens, reasoningTokens, totalTokens: Int?
            let modelUsage: [String: Usage]?
        }

        let timestamp: Double?
        let params: Params
    }

    private struct GrokUsageTurn: Decodable {
        let id: String?
        let timestamp: Double?
        let updatedAt: String?
        let createdAt: String?
        let inputTokens, outputTokens, cachedReadTokens, cacheCreationTokens, reasoningTokens, totalTokens: Int?
        let modelUsage: [String: GrokRecord.Usage]?
        let usage: GrokRecord.Usage?

        var asUsage: GrokRecord.Usage {
            usage ?? GrokRecord.Usage(
                inputTokens: inputTokens,
                outputTokens: outputTokens,
                cachedReadTokens: cachedReadTokens,
                cacheCreationTokens: cacheCreationTokens,
                reasoningTokens: reasoningTokens,
                totalTokens: totalTokens,
                modelUsage: modelUsage
            )
        }
    }

    private struct GrokUsageFile: Decodable {
        let sessionId: String?
        let timestamp: Double?
        let updatedAt: String?
        let lastUpdatedAt: String?
        let inputTokens, outputTokens, cachedReadTokens, cacheCreationTokens, reasoningTokens, totalTokens: Int?
        let modelUsage: [String: GrokRecord.Usage]?
        let usage: GrokRecord.Usage?
        let total: GrokRecord.Usage?
        let turns: [GrokUsageTurn]?
    }

    struct GrokReadStats: Equatable, Sendable {
        var records: [String: ToolDailyUsage]
        var adjustedCount: Int
        var failed: Bool = false
        var errorCode: String? = nil
    }

    struct GrokUsageJSONResult: Equatable, Sendable {
        var session: String
        var isPerTurnDated: Bool
        var turnRecords: [String: ToolDailyUsage]
        var snapshotDay: String?
        var cumulativeTotals: ToolDailyUsage?
        var adjustedCount: Int
        var failed: Bool = false
        var errorCode: String? = nil
    }

    private static let maxTokens = 1_000_000_000_000

    static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).description
    }

    static func geminiChatRoots(home: URL) -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        func isDirectory(_ url: URL) -> Bool {
            let values = try? url.resourceValues(forKeys: keys)
            return values?.isDirectory == true && values?.isSymbolicLink != true
        }
        return [".gemini/tmp", ".cache/.gemini/tmp"].flatMap { path in
            let root = home.appendingPathComponent(path)
            let projects = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            )) ?? []
            return projects.filter(isDirectory).map { $0.appendingPathComponent("chats") }.filter(isDirectory)
        }
    }

    static func read(
        _ file: URL, tool: String, cutoff: Date, now: Date, day: (Date) -> String
    ) -> [String: ToolDailyUsage] {
        readWithStats(file, tool: tool, cutoff: cutoff, now: now, day: day).records
    }

    static func readWithStats(
        _ file: URL, tool: String, cutoff: Date, now: Date, day: (Date) -> String
    ) -> GrokReadStats {
        let decoder = JSONDecoder()
        var rows: [String: ToolDailyUsage] = [:]
        var adjustedCount = 0

        func store(id: String, date: Date, input: Int, cached: Int, write: Int, output: Int) {
            guard date >= cutoff, date <= now else { return }
            let row = ToolDailyUsage(tool: tool, day: day(date), inputTokens: input,
                                     cachedInputTokens: cached, cacheWriteInputTokens: write, outputTokens: output)
            if row.totalTokens > 0 {
                rows[tool + ":" + hash(id)] = row
            }
        }

        if tool == "gemini" {
            let iso = ISO8601DateFormatter()
            iso.formatOptions.insert(.withFractionalSeconds)
            let wholeSeconds = ISO8601DateFormatter()
            var session = ""

            func recordMessage(_ message: GeminiRecord) {
                guard !session.isEmpty, message.type == "gemini", let id = message.id, !id.isEmpty,
                      let stamp = message.timestamp, let date = iso.date(from: stamp) ?? wholeSeconds.date(from: stamp),
                      let tokens = message.tokens,
                      valid([tokens.input, tokens.output, tokens.cached, tokens.thoughts, tokens.tool, tokens.total])
                else { return }
                let cached = tokens.cached ?? 0
                var input = (tokens.input ?? 0) + (tokens.tool ?? 0)
                let output = (tokens.output ?? 0) + (tokens.thoughts ?? 0)
                if let total = tokens.total, total > 0 {
                    // Google prompt tokens include cache reads. Accept legacy exclusive
                    // counters when their authoritative total proves the decomposition.
                    if cached > 0, total == input + output + cached { input += cached }
                    guard total == input + output else { return }
                }
                guard cached <= input else { return }
                store(id: session + ":" + id, date: date, input: input, cached: cached, write: 0, output: output)
            }

            func record(_ envelope: GeminiRecord) {
                if let id = envelope.sessionId { session = id }
                (envelope.messages ?? envelope.update?.messages ?? [envelope]).forEach(recordMessage)
            }

            if file.pathExtension == "json" {
                // Legacy sessions are whole JSON documents. Keep a bound on allocations.
                let bound = 64 * 1024 * 1024
                guard let attributes = try? file.resourceValues(forKeys: [.fileSizeKey]),
                      let size = attributes.fileSize, size <= bound,
                      let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                      data.count <= bound else {
                    return GrokReadStats(records: [:], adjustedCount: 0, failed: true, errorCode: "read_failed")
                }
                if data.isEmpty {
                    return GrokReadStats(records: [:], adjustedCount: 0, failed: false, errorCode: nil)
                }
                guard let envelope = try? decoder.decode(GeminiRecord.self, from: data) else {
                    return GrokReadStats(records: [:], adjustedCount: 0, failed: true, errorCode: "parse_failed")
                }
                record(envelope)
            } else {
                var nonEmptyLines = 0
                var validJSONLines = 0
                let readResult = readLines(file) { line in
                    guard let text = String(data: line, encoding: .utf8) else {
                        nonEmptyLines += 1
                        return
                    }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    nonEmptyLines += 1
                    if (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) != nil {
                        validJSONLines += 1
                    }
                    if let envelope = try? decoder.decode(GeminiRecord.self, from: line) { record(envelope) }
                }
                if !readResult.opened {
                    return GrokReadStats(records: [:], adjustedCount: 0, failed: true, errorCode: "read_failed")
                }
                if nonEmptyLines == 0 && !readResult.trailingData.isEmpty {
                    let trimmed = String(data: readResult.trailingData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "invalid"
                    if !trimmed.isEmpty && (try? JSONSerialization.jsonObject(with: readResult.trailingData) as? [String: Any]) == nil {
                        return GrokReadStats(records: [:], adjustedCount: 0, failed: true, errorCode: "parse_failed")
                    }
                }
                if nonEmptyLines > 0 && validJSONLines < nonEmptyLines {
                    return GrokReadStats(records: rows, adjustedCount: adjustedCount, failed: true, errorCode: "parse_failed")
                }
            }
        } else {
            var nonEmptyLines = 0
            var validJSONLines = 0
            let readResult = readLines(file) { line in
                guard let text = String(data: line, encoding: .utf8) else {
                    nonEmptyLines += 1
                    return
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                nonEmptyLines += 1
                if (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) != nil {
                    validJSONLines += 1
                }
                guard let envelope = try? decoder.decode(GrokRecord.self, from: line),
                      envelope.params.update.sessionUpdate == "turn_completed",
                      let usage = envelope.params.update.usage
                else { return }
                let meta = envelope.params.meta
                let seconds = meta?.agentTimestampMs.flatMap { $0 > 0 ? $0 / 1000 : nil } ?? envelope.timestamp ?? 0
                guard seconds.isFinite, seconds > 0 else { return }
                let date = Date(timeIntervalSince1970: seconds)
                let session = envelope.params.sessionId ?? file.deletingLastPathComponent().lastPathComponent
                guard !session.isEmpty else { return }
                let counts = normalizedGrok(usage)
                guard let counts else { return }
                if counts.adjusted { adjustedCount += 1 }
                let id = meta?.eventId.flatMap { $0.isEmpty ? nil : $0 }
                    ?? "\(seconds):\(counts.fingerprint)"
                store(id: session + ":" + id, date: date, input: counts.input, cached: counts.cached,
                      write: counts.write, output: counts.output)
            }
            if !readResult.opened {
                return GrokReadStats(records: [:], adjustedCount: 0, failed: true, errorCode: "read_failed")
            }
            if nonEmptyLines == 0 && !readResult.trailingData.isEmpty {
                let trimmed = String(data: readResult.trailingData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "invalid"
                if !trimmed.isEmpty && (try? JSONSerialization.jsonObject(with: readResult.trailingData) as? [String: Any]) == nil {
                    return GrokReadStats(records: [:], adjustedCount: 0, failed: true, errorCode: "parse_failed")
                }
            }
            if nonEmptyLines > 0 && validJSONLines < nonEmptyLines {
                return GrokReadStats(records: rows, adjustedCount: adjustedCount, failed: true, errorCode: "parse_failed")
            }
        }
        return GrokReadStats(records: rows, adjustedCount: adjustedCount)
    }

    /// Fallback parser for Grok `usage.json` when `updates.jsonl` lacks `turn_completed` or failed to parse.
    static func readGrokUsageJSON(
        _ file: URL, cutoff: Date, now: Date, day: (Date) -> String
    ) -> GrokReadStats {
        let parsed = readGrokUsageJSONDetail(file, cutoff: cutoff, now: now, day: day)
        if parsed.failed {
            return GrokReadStats(records: [:], adjustedCount: parsed.adjustedCount, failed: true, errorCode: parsed.errorCode)
        }
        if parsed.isPerTurnDated {
            return GrokReadStats(records: parsed.turnRecords, adjustedCount: parsed.adjustedCount)
        }
        if let totals = parsed.cumulativeTotals, totals.totalTokens > 0 {
            let key = "grok:" + hash("usage-json:\(parsed.session):cumulative")
            return GrokReadStats(records: [key: totals], adjustedCount: parsed.adjustedCount)
        }
        return GrokReadStats(records: [:], adjustedCount: parsed.adjustedCount)
    }

    /// Detailed parser for Grok `usage.json` distinguishing per-turn dated records from cumulative snapshots.
    static func readGrokUsageJSONDetail(
        _ file: URL, cutoff: Date, now: Date, day: (Date) -> String
    ) -> GrokUsageJSONResult {
        let bound = 8 * 1024 * 1024
        guard let attrs = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = attrs.fileSize, size <= bound,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            return GrokUsageJSONResult(
                session: file.deletingLastPathComponent().lastPathComponent,
                isPerTurnDated: false,
                turnRecords: [:],
                snapshotDay: nil,
                cumulativeTotals: nil,
                adjustedCount: 0,
                failed: true,
                errorCode: "read_failed"
            )
        }
        if size == 0 || data.isEmpty {
            return GrokUsageJSONResult(
                session: file.deletingLastPathComponent().lastPathComponent,
                isPerTurnDated: false,
                turnRecords: [:],
                snapshotDay: nil,
                cumulativeTotals: nil,
                adjustedCount: 0
            )
        }
        guard let doc = try? JSONDecoder().decode(GrokUsageFile.self, from: data) else {
            return GrokUsageJSONResult(
                session: file.deletingLastPathComponent().lastPathComponent,
                isPerTurnDated: false,
                turnRecords: [:],
                snapshotDay: nil,
                cumulativeTotals: nil,
                adjustedCount: 0,
                failed: true,
                errorCode: "parse_failed"
            )
        }

        func parseDate(stamp: String?, timestamp: Double?, fallback: Date) -> Date {
            if let stamp, let parsed = SharedDateFormatters.shared.iso8601Date(from: stamp) {
                return parsed
            }
            if let ts = timestamp, ts.isFinite, ts > 0 {
                let sec = ts > 10_000_000_000 ? ts / 1000.0 : ts
                return Date(timeIntervalSince1970: sec)
            }
            return fallback
        }

        let docDate = parseDate(
            stamp: doc.updatedAt ?? doc.lastUpdatedAt,
            timestamp: doc.timestamp,
            fallback: attrs.contentModificationDate ?? now
        )
        let session = (doc.sessionId?.isEmpty == false ? doc.sessionId! : file.deletingLastPathComponent().lastPathComponent)
        let maxDate = now.addingTimeInterval(300)

        if let turns = doc.turns, !turns.isEmpty {
            let hasExplicitTurnDate = turns.contains { $0.updatedAt != nil || $0.createdAt != nil || ($0.timestamp ?? 0) > 0 }
            if hasExplicitTurnDate {
                var rows: [String: ToolDailyUsage] = [:]
                var adjustedCount = 0
                for (idx, turn) in turns.enumerated() {
                    let turnDate = parseDate(
                        stamp: turn.updatedAt ?? turn.createdAt,
                        timestamp: turn.timestamp,
                        fallback: docDate
                    )
                    guard turnDate >= cutoff, turnDate <= maxDate else { continue }
                    guard let counts = normalizedGrok(turn.asUsage) else { continue }
                    if counts.adjusted { adjustedCount += 1 }
                    let turnDay = day(turnDate)
                    let row = ToolDailyUsage(
                        tool: "grok",
                        day: turnDay,
                        inputTokens: counts.input,
                        cachedInputTokens: counts.cached,
                        cacheWriteInputTokens: counts.write,
                        outputTokens: counts.output
                    )
                    if row.totalTokens > 0 {
                        let turnKey = turn.id.flatMap { $0.isEmpty ? nil : $0 } ?? "\(idx):\(turnDay):\(counts.fingerprint)"
                        let key = "grok:" + hash("usage-json-turn:\(session):\(turnKey)")
                        rows[key] = row
                    }
                }
                return GrokUsageJSONResult(
                    session: session,
                    isPerTurnDated: true,
                    turnRecords: rows,
                    snapshotDay: nil,
                    cumulativeTotals: nil,
                    adjustedCount: adjustedCount
                )
            }
        }

        guard docDate >= cutoff, docDate <= maxDate else {
            return GrokUsageJSONResult(
                session: session,
                isPerTurnDated: false,
                turnRecords: [:],
                snapshotDay: nil,
                cumulativeTotals: nil,
                adjustedCount: 0
            )
        }

        let usageCandidates: [GrokRecord.Usage]
        if let turns = doc.turns, !turns.isEmpty {
            usageCandidates = turns.map(\.asUsage)
        } else if let nested = doc.usage ?? doc.total {
            usageCandidates = [nested]
        } else {
            usageCandidates = [GrokRecord.Usage(
                inputTokens: doc.inputTokens,
                outputTokens: doc.outputTokens,
                cachedReadTokens: doc.cachedReadTokens,
                cacheCreationTokens: doc.cacheCreationTokens,
                reasoningTokens: doc.reasoningTokens,
                totalTokens: doc.totalTokens,
                modelUsage: doc.modelUsage
            )]
        }

        let snapshotDay = day(docDate)
        var sumInput = 0
        var sumCached = 0
        var sumWrite = 0
        var sumOutput = 0
        var adjustedCount = 0
        for candidate in usageCandidates {
            guard let counts = normalizedGrok(candidate) else { continue }
            if counts.adjusted { adjustedCount += 1 }
            sumInput += counts.input
            sumCached += counts.cached
            sumWrite += counts.write
            sumOutput += counts.output
        }
        let totals = ToolDailyUsage(
            tool: "grok",
            day: snapshotDay,
            inputTokens: sumInput,
            cachedInputTokens: min(sumInput, sumCached),
            cacheWriteInputTokens: sumWrite,
            outputTokens: sumOutput
        )
        return GrokUsageJSONResult(
            session: session,
            isPerTurnDated: false,
            turnRecords: [:],
            snapshotDay: snapshotDay,
            cumulativeTotals: totals.totalTokens > 0 ? totals : nil,
            adjustedCount: adjustedCount
        )
    }

    private static func valid(_ values: [Int?]) -> Bool {
        values.compactMap { $0 }.allSatisfy { (0...maxTokens).contains($0) }
    }

    private static func normalizedGrok(_ usage: GrokRecord.Usage) -> (input: Int, cached: Int, write: Int, output: Int, fingerprint: String, adjusted: Bool)? {
        // A completed turn may have either model splits or the aggregate. Use one,
        // otherwise the same requests would be counted twice.
        let models = usage.modelUsage ?? [:]
        let records = models.isEmpty ? [("", usage)] : models.sorted { $0.key < $1.key }
        var totals = (input: 0, cached: 0, write: 0, output: 0)
        var fingerprints: [String] = []
        var adjusted = false
        for (model, record) in records {
            guard valid([record.inputTokens, record.outputTokens, record.cachedReadTokens,
                         record.cacheCreationTokens, record.reasoningTokens, record.totalTokens]) else { return nil }
            var input = record.inputTokens ?? 0
            let rawOutput = record.outputTokens ?? 0
            let rawCached = record.cachedReadTokens ?? 0
            let rawWrite = record.cacheCreationTokens ?? 0
            let reasoning = record.reasoningTokens ?? 0
            var output = rawOutput

            if reasoning > output {
                output = reasoning
                adjusted = true
            }
            if input == 0 && output == 0, let total = record.totalTokens, total > 0 {
                input = total
                adjusted = true
            }

            let write: Int
            let cached: Int
            if rawCached + rawWrite <= input {
                write = rawWrite
                cached = rawCached
            } else {
                write = min(rawWrite, input)
                cached = min(rawCached, max(0, input - write))
                adjusted = true
            }

            if let recordTotal = record.totalTokens, recordTotal > 0, recordTotal != input + output {
                adjusted = true
            }

            guard totals.input + totals.write + input <= maxTokens,
                  totals.output + output <= maxTokens else { return nil }
            // Both cache fields are included in Grok's input; reasoning is included in output.
            totals.input += input - write
            totals.cached += cached
            totals.write += write
            totals.output += output
            fingerprints.append("\(model):\(input):\(cached):\(write):\(output):\(reasoning)")
        }
        if let total = usage.totalTokens, total > 0, total != totals.input + totals.write + totals.output {
            adjusted = true
        }
        guard totals.input + totals.write + totals.output > 0 else { return nil }
        return (totals.input, totals.cached, totals.write, totals.output, fingerprints.joined(separator: "|"), adjusted)
    }

    private static func readLines(_ file: URL, _ consume: (Data) -> Void) -> (opened: Bool, trailingData: Data) {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return (false, Data()) }
        defer { try? handle.close() }
        let maxLineSize = 16 * 1024 * 1024
        var pending = Data()
        var oversized = false
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: 65536)
            } catch {
                return (false, Data())
            }
            guard let chunk, !chunk.isEmpty else { break }
            var start = chunk.startIndex
            for end in chunk.indices where chunk[end] == 10 {
                if !oversized, pending.count + end - start <= maxLineSize {
                    pending.append(contentsOf: chunk[start..<end])
                    consume(pending)
                }
                pending.removeAll(keepingCapacity: true)
                oversized = false
                start = end + 1
            }
            if !oversized, pending.count + chunk.endIndex - start <= maxLineSize {
                pending.append(contentsOf: chunk[start...])
            } else {
                pending.removeAll(keepingCapacity: true)
                oversized = true
            }
        }
        // An unterminated tail may still be in flight.
        return (true, oversized ? Data() : pending)
    }
}
