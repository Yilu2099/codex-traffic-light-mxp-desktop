import Foundation
import CryptoKit
import SQLite3

/// Only verified user timestamps leave the machine. Text and paths are never stored in this cache or payload.
public struct ToolHumanActivityCollector {
    private struct Event: Codable { var id: String; var tool: String; var stamp: Date }
    private struct CachedFile: Codable { var signature: String; var events: [Event] }
    public init() {}
    public func collect(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date(),
        days: Int = 365,
        environment env: [String: String] = ProcessInfo.processInfo.environment
    ) -> [TeamSessionInteractionSummary] {
        let fm = FileManager.default
        let cache = home.appendingPathComponent(".wanhe-codex-token/tool-human-cache.json")
        let old = (try? Data(contentsOf: cache)).flatMap { try? JSONDecoder().decode([String: CachedFile].self, from: $0) } ?? [:]
        let cutoff = now.addingTimeInterval(-Double(days) * 86400)
        var next: [String: CachedFile] = [:], events: [String: Event] = [:]
        for (tool, root, name) in roots(home, environment: env) {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]) else { continue }
            for case let file as URL in files {
                if ["subagent", "subagents"].contains(file.lastPathComponent) { files.skipDescendants(); continue }
                if tool == "kimi", file.deletingLastPathComponent().lastPathComponent == "agents", file.lastPathComponent != "main" {
                    files.skipDescendants()
                    continue
                }
                guard name.isEmpty ? file.pathExtension == "jsonl" : file.lastPathComponent == name,
                      let v = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]), v.isRegularFile == true,
                      (v.contentModificationDate ?? .distantPast) >= cutoff else { continue }
                let key = digest(file.path), signature = "\(tool == "kimi" ? "v2" : "v1"):\(v.fileSize ?? 0):\((v.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
                let entry = old[key].flatMap { $0.signature == signature ? $0 : nil }
                    ?? CachedFile(signature: signature, events: scan(file, tool: tool, cutoff: cutoff, now: now))
                next[key] = entry
                for e in entry.events where e.stamp >= cutoff && e.stamp <= now { events[e.id] = e }
            }
        }
        collectGrokEvents(home: home, environment: env, cutoff: cutoff, now: now, old: old, next: &next, events: &events)
        collectAntigravityEvents(home: home, cutoff: cutoff, now: now, old: old, next: &next, events: &events)
        let zouzheDB = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite")
        let zouzheWAL = home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite-wal")
        if fm.fileExists(atPath: zouzheDB.path) {
            let key = digest("zouzhe-human:" + zouzheDB.path)
            let dbSig = fileSignature(zouzheDB)
            let walSig = fileSignature(zouzheWAL)
            let signature = "v2-zouzhe:\(dbSig):\(walSig)"
            let entry: CachedFile
            if let cached = old[key], cached.signature == signature {
                entry = cached
            } else if let scanned = scanZouzheHumanEvents(dbURL: zouzheDB, cutoff: cutoff, now: now) {
                entry = CachedFile(signature: signature, events: scanned)
            } else if let cached = old[key] {
                entry = cached
            } else {
                entry = CachedFile(signature: signature, events: [])
            }
            next[key] = entry
            for e in entry.events where e.stamp >= cutoff && e.stamp <= now { events[e.id] = e }
        }
        if let data = try? JSONEncoder().encode(next) {
            try? fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cache, options: .atomic)
        }
        var groups: [String: (tool: String, day: String, daytime: [Date], night: [Date])] = [:]
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let dayFormatter = DateFormatter(); dayFormatter.calendar = calendar; dayFormatter.locale = Locale(identifier: "en_US_POSIX"); dayFormatter.timeZone = calendar.timeZone; dayFormatter.dateFormat = "yyyy-MM-dd"
        for e in events.values {
            let hour = calendar.component(.hour, from: e.stamp)
            let day = dayFormatter.string(from: hour < 5 ? e.stamp.addingTimeInterval(-86400) : e.stamp), key = e.tool + "|" + day
            var g = groups[key] ?? (e.tool, day, [], [])
            if hour >= 5 { g.daytime.append(e.stamp) }
            if hour >= 23 || hour < 5 { g.night.append(e.stamp) }
            groups[key] = g
        }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func unique(_ dates: [Date]) -> [Date] { dates.sorted().reduce(into: []) { result, date in if result.last.map({ date.timeIntervalSince($0) >= 2.5 }) ?? true { result.append(date) } } }
        return groups.values.map { g in
            let d = unique(g.daytime), n = unique(g.night)
            return TeamSessionInteractionSummary(sessionId: "tool:\(g.tool):human-v1", day: g.day,
                firstDayUserAt: d.first.map(iso.string), lastDayUserAt: d.last.map(iso.string), dayTurnCount: d.count,
                lastNightUserAt: n.last.map(iso.string), nightTurnCount: n.count, inputProvenance: "user_submission")
        }.sorted { ($0.day, $0.sessionId) < ($1.day, $1.sessionId) }
    }
    // File changes only accelerate collection; they never establish human activity.
    public func latestLogChange(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Date? {
        var latest: Date?
        func record(_ date: Date?) {
            guard let date else { return }
            if latest == nil || date > latest! { latest = date }
        }
        for (_, root, name) in roots(home, environment: env) {
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for case let file as URL in files {
                if ["subagent", "subagents"].contains(file.lastPathComponent) { files.skipDescendants(); continue }
                guard name.isEmpty ? file.pathExtension == "jsonl" : file.lastPathComponent == name,
                      let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
                record(date)
            }
        }
        for root in ToolTokenUsageCollector.grokSessionRoots(home: home, environment: env) {
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for case let file as URL in files {
                if ["subagent", "subagents"].contains(file.lastPathComponent) { files.skipDescendants(); continue }
                let fileName = file.lastPathComponent
                guard fileName == "updates.jsonl" || fileName == "prompt_history.jsonl" || fileName == "usage.json" else { continue }
                record((try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
            }
        }
        for dir in antigravityConversationDirs(home: home) {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items {
                let ext = item.pathExtension.lowercased()
                guard ext == "db" || ext == "db-wal" || ext == "pb" else { continue }
                record((try? item.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
            }
        }
        for url in [home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite-wal"), home.appendingPathComponent(".zouzhe-t3/userdata/statev2.sqlite")] {
            record((try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate)
        }
        return latest
    }
    private func fileSignature(_ url: URL) -> String {
        guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return "0:0" }
        return "\(v.fileSize ?? 0):\((v.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
    }
    private func antigravityConversationDirs(home: URL) -> [URL] {
        let fm = FileManager.default
        var seen = Set<String>()
        var dirs: [URL] = []
        for name in ["antigravity-cli", "antigravity", "antigravity-ide"] {
            let dir = home.appendingPathComponent(".gemini/\(name)/conversations", isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let canonical = dir.resolvingSymlinksInPath().path
            guard seen.insert(canonical).inserted else { continue }
            dirs.append(dir)
        }
        return dirs
    }
    private func collectGrokEvents(
        home: URL,
        environment env: [String: String],
        cutoff: Date,
        now: Date,
        old: [String: CachedFile],
        next: inout [String: CachedFile],
        events: inout [String: Event]
    ) {
        let fm = FileManager.default
        var seenFiles = Set<String>()
        var dirsWithUpdates = Set<String>()
        var fallbackUsageFiles: [URL] = []
        for root in ToolTokenUsageCollector.grokSessionRoots(home: home, environment: env) {
            guard let files = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]) else { continue }
            for case let file as URL in files {
                if ["subagent", "subagents"].contains(file.lastPathComponent) { files.skipDescendants(); continue }
                let fileName = file.lastPathComponent
                guard fileName == "updates.jsonl" || fileName == "prompt_history.jsonl" || fileName == "usage.json" else { continue }
                guard let v = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      v.isRegularFile == true,
                      (v.contentModificationDate ?? .distantPast) >= cutoff else { continue }
                let canonical = file.resolvingSymlinksInPath().path
                guard seenFiles.insert(canonical).inserted else { continue }
                if fileName == "usage.json" {
                    fallbackUsageFiles.append(file)
                    continue
                }
                let key = digest("grok-human:" + canonical)
                let signature = "v1-grok-\(fileName):\(v.fileSize ?? 0):\((v.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
                let entry: CachedFile
                if let cached = old[key], cached.signature == signature {
                    entry = cached
                } else if fileName == "updates.jsonl" {
                    entry = CachedFile(signature: signature, events: scanGrokUpdates(file, cutoff: cutoff, now: now))
                } else {
                    entry = CachedFile(signature: signature, events: scanGrokPromptHistory(file, cutoff: cutoff, now: now))
                }
                next[key] = entry
                if fileName == "updates.jsonl", !entry.events.isEmpty {
                    dirsWithUpdates.insert(file.deletingLastPathComponent().resolvingSymlinksInPath().path)
                }
                for e in entry.events where e.stamp >= cutoff && e.stamp <= now { events[e.id] = e }
            }
        }
        for file in fallbackUsageFiles {
            let dirKey = file.deletingLastPathComponent().resolvingSymlinksInPath().path
            if dirsWithUpdates.contains(dirKey) { continue }
            guard let v = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            let canonical = file.resolvingSymlinksInPath().path
            let key = digest("grok-usage-human:" + canonical)
            let signature = "v1-grok-usage:\(v.fileSize ?? 0):\((v.contentModificationDate ?? .distantPast).timeIntervalSince1970)"
            let entry = old[key].flatMap { $0.signature == signature ? $0 : nil }
                ?? CachedFile(signature: signature, events: scanGrokUsageJSON(file, cutoff: cutoff, now: now))
            next[key] = entry
            for e in entry.events where e.stamp >= cutoff && e.stamp <= now { events[e.id] = e }
        }
    }
    private func parseFlexibleTimestamp(_ value: Any?) -> Date? {
        if let num = value as? NSNumber {
            let raw = num.doubleValue
            guard raw.isFinite, raw > 0 else { return nil }
            let sec = raw > 10_000_000_000 ? raw / 1000.0 : raw
            return Date(timeIntervalSince1970: sec)
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if let iso = SharedDateFormatters.shared.iso8601Date(from: trimmed) { return iso }
            if let raw = Double(trimmed), raw.isFinite, raw > 0 {
                let sec = raw > 10_000_000_000 ? raw / 1000.0 : raw
                return Date(timeIntervalSince1970: sec)
            }
        }
        return nil
    }
    private func scanGrokUpdates(_ file: URL, cutoff: Date, now: Date) -> [Event] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        let maxDate = now.addingTimeInterval(300)
        var buffer = Data(), discarding = false
        var userEventsById: [String: Event] = [:]
        var turnEvents: [Event] = []
        let dirDigest = digest(file.deletingLastPathComponent().resolvingSymlinksInPath().path)
        func consume(_ line: Data) {
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let params = o["params"] as? [String: Any],
                  let update = params["update"] as? [String: Any],
                  let kind = update["sessionUpdate"] as? String else { return }
            let meta = params["_meta"] as? [String: Any] ?? [:]
            let updateMeta = update["_meta"] as? [String: Any] ?? [:]
            guard o["automated"] as? Bool != true, o["scheduled"] as? Bool != true,
                  params["automated"] as? Bool != true, params["scheduled"] as? Bool != true,
                  meta["automated"] as? Bool != true, meta["scheduled"] as? Bool != true else { return }
            let stamp = parseFlexibleTimestamp(meta["agentTimestampMs"])
                ?? parseFlexibleTimestamp(o["timestamp"])
            guard let stamp, stamp >= cutoff, stamp <= maxDate else { return }
            let clampedStamp = min(stamp, now)
            let session = (params["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? dirDigest
            if kind == "user_message_chunk" || kind == "user_message" {
                let hasContent: Bool
                if let text = update["content"] as? String {
                    hasContent = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                } else if let contentObj = update["content"] as? [String: Any] {
                    let text = (contentObj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let ctype = (contentObj["type"] as? String ?? "").lowercased()
                    hasContent = !text.isEmpty || ctype == "image" || ctype == "image_url" || contentObj["data"] != nil
                } else {
                    hasContent = false
                }
                guard hasContent else { return }
                let idPart: String
                if let promptIdx = updateMeta["promptIndex"] {
                    idPart = "\(session):prompt:\(promptIdx)"
                } else if let eventId = meta["eventId"] as? String, !eventId.isEmpty {
                    idPart = "\(session):event:\(eventId)"
                } else {
                    idPart = "\(session):ts:\(Int(stamp.timeIntervalSince1970))"
                }
                let id = digest("grok|" + idPart)
                if let existing = userEventsById[id] {
                    if clampedStamp < existing.stamp {
                        userEventsById[id] = Event(id: id, tool: "grok", stamp: clampedStamp)
                    }
                } else {
                    userEventsById[id] = Event(id: id, tool: "grok", stamp: clampedStamp)
                }
            } else if kind == "turn_completed" {
                let idPart: String
                if let promptId = update["prompt_id"] as? String, !promptId.isEmpty {
                    idPart = "\(session):turn:\(promptId)"
                } else if let eventId = meta["eventId"] as? String, !eventId.isEmpty {
                    idPart = "\(session):turn-event:\(eventId)"
                } else {
                    idPart = "\(session):turn-ts:\(Int(stamp.timeIntervalSince1970))"
                }
                turnEvents.append(Event(id: digest("grok|" + idPart), tool: "grok", stamp: clampedStamp))
            }
        }
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                if !discarding && end - buffer.startIndex <= 16 * 1024 * 1024 {
                    consume(buffer.subdata(in: buffer.startIndex..<end))
                }
                buffer.removeSubrange(buffer.startIndex...end)
                discarding = false
            }
            if buffer.count > 16 * 1024 * 1024 {
                buffer.removeAll(keepingCapacity: false)
                discarding = true
            }
        }
        if !discarding && !buffer.isEmpty && buffer.count <= 16 * 1024 * 1024 {
            consume(buffer)
        }
        return userEventsById.isEmpty ? turnEvents : Array(userEventsById.values)
    }
    private func scanGrokPromptHistory(_ file: URL, cutoff: Date, now: Date) -> [Event] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        let maxDate = now.addingTimeInterval(300)
        var buffer = Data(), discarding = false
        var events: [Event] = []
        let dirDigest = digest(file.deletingLastPathComponent().resolvingSymlinksInPath().path)
        func consume(_ line: Data) {
            guard let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  o["automated"] as? Bool != true, o["scheduled"] as? Bool != true,
                  let prompt = o["prompt"] as? String, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let stamp = parseFlexibleTimestamp(o["timestamp"]),
                  stamp >= cutoff, stamp <= maxDate else { return }
            let session = (o["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? dirDigest
            let id = digest("grok-prompt|\(session)|\(Int(stamp.timeIntervalSince1970))")
            events.append(Event(id: id, tool: "grok", stamp: min(stamp, now)))
        }
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                if !discarding && end - buffer.startIndex <= 16 * 1024 * 1024 {
                    consume(buffer.subdata(in: buffer.startIndex..<end))
                }
                buffer.removeSubrange(buffer.startIndex...end)
                discarding = false
            }
            if buffer.count > 16 * 1024 * 1024 {
                buffer.removeAll(keepingCapacity: false)
                discarding = true
            }
        }
        if !discarding && !buffer.isEmpty && buffer.count <= 16 * 1024 * 1024 {
            consume(buffer)
        }
        return events
    }
    private func scanGrokUsageJSON(_ file: URL, cutoff: Date, now: Date) -> [Event] {
        let bound = 8 * 1024 * 1024
        guard let attrs = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = attrs.fileSize, size > 0, size <= bound,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let doc = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let maxDate = now.addingTimeInterval(300)
        let session = (doc["sessionId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? digest(file.deletingLastPathComponent().resolvingSymlinksInPath().path)
        let docDate = parseFlexibleTimestamp(doc["updatedAt"])
            ?? parseFlexibleTimestamp(doc["lastUpdatedAt"])
            ?? parseFlexibleTimestamp(doc["timestamp"])
            ?? attrs.contentModificationDate
        if let turns = doc["turns"] as? [[String: Any]], !turns.isEmpty {
            var events: [Event] = []
            for (idx, turn) in turns.enumerated() {
                guard let stamp = parseFlexibleTimestamp(turn["updatedAt"])
                    ?? parseFlexibleTimestamp(turn["createdAt"])
                    ?? parseFlexibleTimestamp(turn["timestamp"])
                    ?? docDate,
                      stamp >= cutoff, stamp <= maxDate else { continue }
                let turnID = (turn["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(idx):\(Int(stamp.timeIntervalSince1970))"
                events.append(Event(id: digest("grok-usage|\(session)|\(turnID)"), tool: "grok", stamp: min(stamp, now)))
            }
            if !events.isEmpty { return events }
        }
        let hasUsage = (doc["inputTokens"] as? NSNumber)?.intValue ?? 0 > 0
            || (doc["outputTokens"] as? NSNumber)?.intValue ?? 0 > 0
            || (doc["totalTokens"] as? NSNumber)?.intValue ?? 0 > 0
            || doc["usage"] is [String: Any]
            || doc["total"] is [String: Any]
            || doc["modelUsage"] is [String: Any]
        guard hasUsage, let stamp = docDate, stamp >= cutoff, stamp <= maxDate else { return [] }
        return [Event(id: digest("grok-usage|\(session)|\(Int(stamp.timeIntervalSince1970))"), tool: "grok", stamp: min(stamp, now))]
    }
    private func collectAntigravityEvents(
        home: URL,
        cutoff: Date,
        now: Date,
        old: [String: CachedFile],
        next: inout [String: CachedFile],
        events: inout [String: Event]
    ) {
        let fm = FileManager.default
        let maxDate = now.addingTimeInterval(300)
        for dir in antigravityConversationDirs(home: home) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            var dbStems = Set<String>()
            var dbFiles: [URL] = []
            var pbFiles: [URL] = []
            for item in items {
                let ext = item.pathExtension.lowercased()
                if ext == "db" {
                    dbStems.insert(item.deletingPathExtension().lastPathComponent)
                    dbFiles.append(item)
                } else if ext == "pb" {
                    pbFiles.append(item)
                }
            }
            for dbURL in dbFiles {
                let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
                let dbMtime = (try? dbURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let walMtime = (try? walURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                guard max(dbMtime, walMtime) >= cutoff else { continue }
                let canonical = dbURL.resolvingSymlinksInPath().path
                let key = digest("ag-human-db:" + canonical)
                let signature = "v1-ag-db:\(fileSignature(dbURL))|\(fileSignature(walURL))"
                let entry: CachedFile
                if let cached = old[key], cached.signature == signature {
                    entry = cached
                } else if let scanned = scanAntigravityDB(dbURL: dbURL, canonicalKey: key, cutoff: cutoff, now: now) {
                    entry = CachedFile(signature: signature, events: scanned)
                } else if let cached = old[key] {
                    entry = cached
                } else {
                    entry = CachedFile(signature: signature, events: [])
                }
                next[key] = entry
                for e in entry.events where e.stamp >= cutoff && e.stamp <= now { events[e.id] = e }
            }
            for pbURL in pbFiles {
                let stem = pbURL.deletingPathExtension().lastPathComponent
                if dbStems.contains(stem) { continue }
                guard let v = try? pbURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                      v.isRegularFile == true,
                      (v.fileSize ?? 0) > 0,
                      let mtime = v.contentModificationDate,
                      mtime >= cutoff, mtime <= maxDate else { continue }
                let canonical = pbURL.resolvingSymlinksInPath().path
                let key = digest("ag-human-pb:" + canonical)
                let stamp = min(mtime, now)
                let event = Event(id: digest("antigravity-pb|\(key)|\(Int(stamp.timeIntervalSince1970))"), tool: "antigravity", stamp: stamp)
                events[event.id] = event
            }
        }
    }
    private func scanAntigravityDB(dbURL: URL, canonicalKey: String, cutoff: Date, now: Date) -> [Event]? {
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let walSize = (try? walURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if walSize == 0, let direct = queryAntigravityDB(path: dbURL.path, canonicalKey: canonicalKey, cutoff: cutoff, now: now, readWrite: false) {
            return direct
        }
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("wanhe-ag-human-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempDir) }
            let dst = tempDir.appendingPathComponent(dbURL.lastPathComponent)
            try fm.copyItem(at: dbURL, to: dst)
            if walSize > 0, fm.fileExists(atPath: walURL.path) {
                try? fm.copyItem(at: walURL, to: URL(fileURLWithPath: dst.path + "-wal"))
            }
            return queryAntigravityDB(path: dst.path, canonicalKey: canonicalKey, cutoff: cutoff, now: now, readWrite: true)
        } catch {
            return nil
        }
    }
    private func queryAntigravityDB(path: String, canonicalKey: String, cutoff: Date, now: Date, readWrite: Bool) -> [Event]? {
        var db: OpaquePointer?
        let flags = (readWrite ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 150)

        guard let tables = sqliteTables(db) else { return nil }
        if tables.contains("parent_references"), hasAnyRow(db, table: "parent_references") {
            return []
        }

        let maxDate = now.addingTimeInterval(300)
        var result: [Event] = []
        if tables.contains("steps") {
            let cols = sqliteColumns(db, table: "steps")
            if cols.contains("step_type") && cols.contains("metadata") {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps WHERE step_type = 14 AND metadata IS NOT NULL", -1, &stmt, nil) == SQLITE_OK,
                      let stmt else { return nil }
                defer { sqlite3_finalize(stmt) }
                while true {
                    let rc = sqlite3_step(stmt)
                    if rc == SQLITE_DONE { break }
                    guard rc == SQLITE_ROW else { return nil }
                    let idx = Int(sqlite3_column_int64(stmt, 0))
                    guard let ptr = sqlite3_column_blob(stmt, 1) else { continue }
                    let len = Int(sqlite3_column_bytes(stmt, 1))
                    guard len > 0 else { continue }
                    let blob = Data(bytes: ptr, count: len)
                    guard let root = ProtobufLite.parse(blob),
                          let stamp = root.bytes(for: 1).flatMap(ProtobufLite.timestamp)
                            ?? root.bytes(for: 8).flatMap(ProtobufLite.timestamp),
                          stamp >= cutoff, stamp <= maxDate else { continue }
                    result.append(Event(id: digest("antigravity|\(canonicalKey):\(idx)"), tool: "antigravity", stamp: min(stamp, now)))
                }
                return result
            }
        }
        if tables.contains("trajectory_metadata_blob") {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT data FROM trajectory_metadata_blob LIMIT 1", -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_blob(stmt, 0) {
                    let len = Int(sqlite3_column_bytes(stmt, 0))
                    if len > 0,
                       let root = ProtobufLite.parse(Data(bytes: ptr, count: len)),
                       let tsBytes = root.bytes(for: 2),
                       let stamp = ProtobufLite.timestamp(tsBytes),
                       stamp >= cutoff, stamp <= maxDate {
                        result.append(Event(id: digest("antigravity|\(canonicalKey):traj"), tool: "antigravity", stamp: min(stamp, now)))
                    }
                }
            }
        }
        return result
    }
    private func sqliteTables(_ db: OpaquePointer) -> Set<String>? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'table'", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        var result = Set<String>()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let ptr = sqlite3_column_text(stmt, 0) { result.insert(String(cString: ptr)) }
            } else if rc == SQLITE_DONE {
                return result
            } else {
                return nil
            }
        }
    }
    private func sqliteColumns(_ db: OpaquePointer, table: String) -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        var cols = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(stmt, 1) { cols.insert(String(cString: ptr)) }
        }
        return cols
    }
    private func hasAnyRow(_ db: OpaquePointer, table: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM \(table) LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }
    private func classifyZouzheTool(_ hints: [String?]) -> String {
        let joined = hints.compactMap { $0?.lowercased() }.joined(separator: " ")
        if joined.contains("grok") { return "grok" }
        if joined.contains("antigravity") { return "antigravity" }
        return "zouzhe"
    }
    private func scanZouzheHumanEvents(dbURL: URL, cutoff: Date, now: Date) -> [Event]? {
        if let direct = queryZouzheHumanEvents(path: dbURL.path, cutoff: cutoff, now: now, readWrite: false) {
            return direct
        }
        let fm = FileManager.default
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        let tempDir = fm.temporaryDirectory.appendingPathComponent("wanhe-zouzhe-human-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempDir) }
            let dst = tempDir.appendingPathComponent(dbURL.lastPathComponent)
            try fm.copyItem(at: dbURL, to: dst)
            if fm.fileExists(atPath: walURL.path) {
                try? fm.copyItem(at: walURL, to: URL(fileURLWithPath: dst.path + "-wal"))
            }
            return queryZouzheHumanEvents(path: dst.path, cutoff: cutoff, now: now, readWrite: true)
        } catch {
            return nil
        }
    }
    private func queryZouzheHumanEvents(path: String, cutoff: Date, now: Date, readWrite: Bool) -> [Event]? {
        var db: OpaquePointer?
        let flags = (readWrite ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)

        guard let tables = sqliteTables(db) else { return nil }
        let hasThreads = tables.contains("orchestration_v2_projection_threads")
        let threadCols = hasThreads ? sqliteColumns(db, table: "orchestration_v2_projection_threads") : []
        var result: [Event] = []
        var threadsWithMessages = Set<String>()

        if tables.contains("orchestration_v2_projection_messages") {
            let dpExpr = threadCols.contains("default_provider") ? "t.default_provider" : "NULL"
            let piExpr = threadCols.contains("provider_instance_id") ? "t.provider_instance_id" : "NULL"
            let aptExpr = threadCols.contains("active_provider_thread_id") ? "t.active_provider_thread_id" : "NULL"
            let joinClause = hasThreads ? "LEFT JOIN orchestration_v2_projection_threads AS t ON t.thread_id = m.thread_id" : ""
            let subagentFilter = hasThreads
                ? "AND COALESCE(json_extract(t.payload_json, '$.lineage.relationshipToParent'), '') != 'subagent'"
                : ""
            let payloadProviderExpr = hasThreads ? "json_extract(t.payload_json, '$.providerInstanceId')" : "NULL"
            let payloadModelExpr = hasThreads ? "json_extract(t.payload_json, '$.modelSelection.model')" : "NULL"
            let payloadActiveExpr = hasThreads ? "json_extract(t.payload_json, '$.activeProviderThreadId')" : "NULL"
            let sql = """
                SELECT m.message_id, m.thread_id, m.created_at,
                       \(dpExpr), \(piExpr), \(aptExpr),
                       \(payloadProviderExpr), \(payloadModelExpr), \(payloadActiveExpr)
                FROM orchestration_v2_projection_messages AS m
                \(joinClause)
                WHERE m.role = 'user'
                  AND m.streaming = 0
                  AND COALESCE(json_extract(m.payload_json, '$.createdBy'), 'user') = 'user'
                  AND json_extract(m.payload_json, '$.notification') IS NULL
                  AND json_extract(m.payload_json, '$.delegatedCompletion') IS NULL
                  \(subagentFilter)
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { return nil }
                guard let idPtr = sqlite3_column_text(stmt, 0),
                      let tsPtr = sqlite3_column_text(stmt, 2) else { continue }
                let id = String(cString: idPtr)
                let threadId = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                let ts = String(cString: tsPtr)
                guard !id.isEmpty,
                      let stamp = SharedDateFormatters.shared.iso8601Date(from: ts),
                      stamp >= cutoff, stamp <= now else { continue }
                let hints: [String?] = (3...8).map { col in
                    sqlite3_column_text(stmt, Int32(col)).map { String(cString: $0) }
                }
                let tool = classifyZouzheTool(hints)
                if !threadId.isEmpty { threadsWithMessages.insert(threadId) }
                result.append(Event(id: digest("zouzhe|\(tool)|" + id), tool: tool, stamp: stamp))
            }
        }

        if tables.contains("orchestration_v2_projection_provider_turns") {
            let turnCols = sqliteColumns(db, table: "orchestration_v2_projection_provider_turns")
            let hasThreadId = turnCols.contains("thread_id")
            let threadColExpr = hasThreadId ? "pt.thread_id" : "NULL"
            let joinClause = (hasThreadId && hasThreads)
                ? "LEFT JOIN orchestration_v2_projection_threads AS t ON t.thread_id = pt.thread_id"
                : ""
            let subagentFilter = (hasThreadId && hasThreads)
                ? "AND COALESCE(json_extract(t.payload_json, '$.lineage.relationshipToParent'), '') != 'subagent'"
                : ""
            let sql = """
                SELECT pt.provider_turn_id, \(threadColExpr), pt.started_at, pt.completed_at
                FROM orchestration_v2_projection_provider_turns AS pt
                \(joinClause)
                WHERE (LOWER(pt.provider_turn_id) LIKE '%grok%' OR LOWER(pt.provider_turn_id) LIKE '%antigravity%')
                  AND pt.status IN ('completed', 'running', 'interrupted')
                  \(subagentFilter)
                """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let turnPtr = sqlite3_column_text(stmt, 0) else { continue }
                    let turnID = String(cString: turnPtr)
                    let threadID = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    if !threadID.isEmpty && threadsWithMessages.contains(threadID) { continue }
                    let startedAt = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                    let completedAt = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                    guard let rawTS = startedAt ?? completedAt,
                          let stamp = SharedDateFormatters.shared.iso8601Date(from: rawTS),
                          stamp >= cutoff, stamp <= now else { continue }
                    let lower = turnID.lowercased()
                    let tool = lower.contains("grok") ? "grok" : "antigravity"
                    result.append(Event(id: digest("zouzhe-turn|\(tool)|" + turnID), tool: tool, stamp: stamp))
                }
            }
        }
        return result
    }
    private func roots(_ home: URL, environment env: [String: String]) -> [(String, URL, String)] {
        return [("claude", URL(fileURLWithPath: env["CLAUDE_CONFIG_DIR"] ?? home.appendingPathComponent(".claude").path).appendingPathComponent("projects"), "")]
            + ClaudeTokenUsageCollector.t3ProviderRoots(home: home).map { ("claude", $0, "") }
            + ToolTokenUsageCollector.kimiSessionRoots(home: home, environment: env).map { ("kimi", $0, "wire.jsonl") }
            + [("muse", URL(fileURLWithPath: env["XDG_DATA_HOME"] ?? home.appendingPathComponent(".local/share").path).appendingPathComponent("muse/sessions"), "session.jsonl")]
    }
    private func digest(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func scan(_ file: URL, tool: String, cutoff: Date, now: Date) -> [Event] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        var buffer = Data(), events: [Event] = [], discarding = false
        func read(_ line: Data) {
            guard let item = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
            let items: [[String: Any]]
            if tool == "muse", let children = item["children"] as? [[String: Any]] {
                items = children.compactMap { ($0["record_json"] as? String)?.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
            } else { items = [item] }
            for item in items { if let e = event(item, tool: tool, file: file), e.stamp >= cutoff && e.stamp <= now { events.append(e) } }
        }
        while let chunk = try? handle.read(upToCount: 65536), !chunk.isEmpty {
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                if !discarding && end - buffer.startIndex <= 16 * 1024 * 1024 { read(buffer.subdata(in: buffer.startIndex..<end)) }
                buffer.removeSubrange(buffer.startIndex...end); discarding = false
            }
            if buffer.count > 16 * 1024 * 1024 { buffer.removeAll(keepingCapacity: false); discarding = true }
        }
        return events // An unfinished tail is retried when its file changes.
    }
    private func event(_ o: [String: Any], tool: String, file: URL) -> Event? {
        var stamp: Date?, id: String?
        func object(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }
        if tool == "claude" {
            let message = object(o["message"]), origin = object(o["origin"])["kind"] as? String
            let blocks = message["content"] as? [[String: Any]] ?? []
            let text = message["content"] as? String ?? blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
            guard o["type"] as? String == "user", message["role"] as? String == "user",
                  o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true, o["isCompactSummary"] as? Bool != true,
                  origin == nil || origin == "human", (o["turnOrigin"] as? String).map({ $0 == "human" }) ?? true,
                  origin == "human" || !( ["sdk", "system"].contains(o["promptSource"] as? String ?? "") ),
                  origin == "human" || o["turnOrigin"] as? String == "human" || o["entrypoint"] as? String == "claude-desktop",
                  !blocks.contains(where: { $0["type"] as? String == "tool_result" }),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || blocks.contains(where: { $0["type"] as? String == "image" }) else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !["<task-notification>", "<local-command-", "<command-message>", "This session is being continued from a previous conversation"].contains(where: { trimmed.hasPrefix($0) }) else { return nil }
            let raw = o["timestamp"] as? String ?? "", iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            stamp = iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw); id = o["uuid"] as? String
        } else if tool == "kimi" {
            let input = o["input"] as? [[String: Any]] ?? []
            let text = (o["input"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hasInput = !text.isEmpty || input.contains { block in
                (block["type"] as? String == "text" && !(block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                || (block["type"] as? String == "image_url" && block["imageUrl"] != nil)
            }
            guard ["turn.prompt", "turn.steer"].contains(o["type"] as? String ?? ""), object(o["origin"])["kind"] as? String == "user",
                  o["automated"] as? Bool != true, o["scheduled"] as? Bool != true,
                  hasInput, let time = o["time"] as? NSNumber else { return nil }
            stamp = Date(timeIntervalSince1970: time.doubleValue / 1000)
            id = o["promptId"] as? String ?? (o["agentId"] as? String).map { $0 + ":" + time.stringValue }
            if id == nil, file.path.hasSuffix("/agents/main/wire.jsonl") {
                id = file.pathComponents.suffix(4).joined(separator: "/") + ":" + time.stringValue
            }
        } else if tool == "muse" {
            let payload = object(o["payload"]), e = object(payload["event"]), stream = object(o["stream"])
            guard o["payload_type"] as? String == "runtime.session", payload["kind"] as? String == "run", stream["kind"] as? String == "session",
                  e["kind"] as? String == "started", let prompt = e["prompt"] as? String, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ["human", "user"].contains(object(e["origin"])["kind"] as? String ?? ""), e["scheduled"] as? Bool != true, e["automated"] as? Bool != true,
                  let time = o["recorded_at"] as? NSNumber else { return nil }
            stamp = Date(timeIntervalSince1970: time.doubleValue / 1_000_000)
            id = o["id"] as? String ?? (stream["id"] as? String).flatMap { session in (o["sequence"] as? NSNumber).map { session + ":" + $0.stringValue } }
        }
        guard let stamp, let id, !id.isEmpty, stamp.timeIntervalSince1970.isFinite else { return nil }
        return Event(id: digest(tool + "|" + id), tool: tool, stamp: stamp)
    }
}
