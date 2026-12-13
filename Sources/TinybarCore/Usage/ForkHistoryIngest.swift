import Foundation

/// Counts Grok Build 2.0's history (fork ADR 5) and `RemoteHosts`' Grok 1.x and Antigravity
/// history through upstream's readers (fork ADR 4). Kept apart from `UsageStore.swift` so the daily
/// rebase onto upstream stays clean; `ingestAll` calls in once.
extension UsageStore {
    /// `fork_cursor`: each read file's stamp. `fork_record`: what was counted for each response,
    /// so a later, fuller read of the same one adds only the difference. `fork_key`: every id a
    /// response is known by. Stores from before upstream read Grok also have a `cost_micros` column,
    /// left unused.
    static let forkHistorySchema = """
    CREATE TABLE IF NOT EXISTS fork_cursor (path TEXT PRIMARY KEY, stamp TEXT NOT NULL, offset INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;
    CREATE TABLE IF NOT EXISTS fork_record (
        id INTEGER PRIMARY KEY,
        day TEXT NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        project TEXT NOT NULL,
        input INTEGER NOT NULL,
        output INTEGER NOT NULL,
        cache_write INTEGER NOT NULL,
        cache_read INTEGER NOT NULL,
        machine TEXT NOT NULL DEFAULT ''
    );
    CREATE INDEX IF NOT EXISTS fork_record_day ON fork_record (day);
    CREATE TABLE IF NOT EXISTS fork_key (key TEXT PRIMARY KEY, record INTEGER NOT NULL) WITHOUT ROWID;
    """

    /// Reads what changed since the last call, here and on `RemoteHosts`. A file or database that
    /// can't be read is left for the next one and doesn't stop the others. Returns the responses added.
    @discardableResult
    func ingestForkHistory(
        grokBuildRoot: URL? = GrokBuildHistory.sessionsRoot(),
        hosts: [String] = RemoteHosts.all) throws -> Int
    {
        try db.exec(Self.forkHistorySchema)
        var added = 0
        // Remote files are never in the watcher's changes, so each host's folder is listed every time.
        for root in RemoteLogs.grokRoots(hosts) {
            added += try ingestGrok(root: root, only: nil).recordsAdded
        }
        if let grokBuildRoot {
            for path in GrokBuildHistory.usageFiles(in: grokBuildRoot) {
                guard let stamp = Self.stamp(path) else { continue }
                let key = Self.stampKey(stamp, nil)
                guard try forkCursor(path)?.stamp != key, let records = GrokBuildHistory.read(usageFile: path) else { continue }
                try db.transaction {
                    added += try count(records, provider: .grok, machine: RemoteHosts.thisMac)
                    try saveForkCursor(path, stamp: key, offset: 0)
                }
            }
        }
        for host in hosts {
            for file in RemoteLogs.grokBuildUsageFiles(host) ?? [] {
                let key = Self.stampKey(file.stamp, nil)
                guard try forkCursor(file.path)?.stamp != key, let session = RemoteLogs.grokBuildSession(file.path),
                      let records = GrokBuildHistory.records(usage: session.usage, meta: session.meta)
                else { continue }
                try db.transaction {
                    added += try count(records, provider: .grok, machine: host)
                    try saveForkCursor(file.path, stamp: key, offset: 0)
                }
            }
        }
        for host in hosts {
            for database in RemoteLogs.antigravityDatabases(host) ?? [] {
                let signature = "\(database.stamp.size):\(database.stamp.mtime)"
                    + (database.wal.map { "/\($0.size):\($0.mtime)" } ?? "")
                let cursor = try db.run("SELECT inode, stamp, next FROM gemini_cursor WHERE path = ?", [.text(database.path)]).first
                let sameFile = cursor?[0].int == database.stamp.inode
                if sameFile, cursor?[1].text == signature { continue }
                let next = sameFile ? cursor?[2].int ?? 0 : 0
                guard let reading = Self.readRemoteGemini(database, from: next) else { continue }
                try db.transaction {
                    for row in reading.rows {
                        try db.run("INSERT OR IGNORE INTO gemini_response (key) VALUES (?)", [.text(row.key)])
                        guard db.changes > 0 else { continue }
                        try addTokens(day: DayKey.string(for: row.record.timestamp), provider: .gemini, model: row.record.model,
                                      project: projects.project(for: row.record.cwd), machine: host, row.record.tokens)
                        added += 1
                    }
                    try db.run("INSERT OR REPLACE INTO gemini_cursor (path, inode, stamp, next) VALUES (?, ?, ?, ?)",
                               [.text(database.path), .int(database.stamp.inode), .text(signature), .int(reading.next)])
                }
            }
        }
        return added
    }

    /// A remote conversation's usage, read through upstream's `GeminiHistory` from a snapshot copied
    /// here and removed after.
    private static func readRemoteGemini(_ database: RemoteLogs.RemoteDatabase, from start: Int64) -> GeminiHistory.Reading? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tinybar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Keep the file's basename so `GeminiHistory.read` derives the same fallback key.
        let copy = dir.appendingPathComponent((database.path as NSString).lastPathComponent)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil,
              (try? RemoteLogs.copyDatabase(database.path, to: copy)) != nil
        else { return nil }
        return GeminiHistory.read(database: copy, from: start)
    }

    /// Adds each record, or what it holds beyond the copy already counted. Returns the new ones.
    /// A response already counted on another machine, as a copied session holds it, stays with that one.
    private func count(_ records: [HistoryRecord], provider: ProviderID, machine: String) throws -> Int {
        var added = 0
        for record in records {
            let quoted = record.keys.map { _ in "?" }.joined(separator: ", ")
            let existing = try db.run("SELECT record FROM fork_key WHERE key IN (\(quoted)) LIMIT 1", record.keys.map { .text($0) }).first?.first?.int
            if let id = existing, let row = try db.run(
                "SELECT day, model, project, input, output, cache_write, cache_read, machine FROM fork_record WHERE id = ?", [.int(id)]).first
            {
                let had = TokenCounts(input: row[3].int, output: row[4].int, cacheWrite: row[5].int, cacheRead: row[6].int)
                let now = TokenCounts(
                    input: max(had.input, record.tokens.input), output: max(had.output, record.tokens.output),
                    cacheWrite: max(had.cacheWrite, record.tokens.cacheWrite), cacheRead: max(had.cacheRead, record.tokens.cacheRead))
                if now != had {
                    try addTokens(day: row[0].text ?? "", provider: provider, model: row[1].text ?? "", project: row[2].text ?? "",
                                  machine: row[7].text ?? RemoteHosts.thisMac, { var d = now; d += -had; return d }())
                    try db.run("""
                    UPDATE fork_record SET input = ?, output = ?, cache_write = ?, cache_read = ? WHERE id = ?
                    """, [.int(now.input), .int(now.output), .int(now.cacheWrite), .int(now.cacheRead), .int(id)])
                }
                for key in record.keys { try db.run("INSERT OR IGNORE INTO fork_key (key, record) VALUES (?, ?)", [.text(key), .int(id)]) }
                continue
            }
            let day = DayKey.string(for: record.timestamp)
            let model = ModelName.normalize(record.model)
            let project = projects.project(for: record.cwd)
            try db.run("""
            INSERT INTO fork_record (day, provider, model, project, input, output, cache_write, cache_read, machine)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(day), .text(provider.rawValue), .text(model), .text(project), .int(record.tokens.input), .int(record.tokens.output),
                  .int(record.tokens.cacheWrite), .int(record.tokens.cacheRead), .text(machine)])
            guard let id = try db.run("SELECT last_insert_rowid()").first?.first?.int else { continue }
            for key in record.keys { try db.run("INSERT OR IGNORE INTO fork_key (key, record) VALUES (?, ?)", [.text(key), .int(id)]) }
            try addDaily(day: day, provider: provider, model: model, project: project, machine: machine, record.tokens)
            let t = record.tokens, calls = max(record.calls, 1)
            let perCall = TokenCounts(input: t.input / calls, output: t.output / calls, cacheWrite: t.cacheWrite / calls, cacheRead: t.cacheRead / calls)
            if let band = ContextBand.of(perCall) {
                try addLong(day: day, provider: provider, model: model, project: project, machine: machine, band: band, t)
            }
            added += 1
        }
        return added
    }

    private func forkCursor(_ path: String) throws -> (stamp: String, offset: Int64)? {
        try db.run("SELECT stamp, offset FROM fork_cursor WHERE path = ?", [.text(path)]).first.map { ($0[0].text ?? "", $0[1].int) }
    }

    private func saveForkCursor(_ path: String, stamp: String, offset: Int64) throws {
        try db.run("INSERT OR REPLACE INTO fork_cursor (path, stamp, offset) VALUES (?, ?, ?)", [.text(path), .text(stamp), .int(offset)])
    }

    /// A file's stamp, with an optional WAL beside it.
    private static func stampKey(_ file: FileStamp, _ wal: FileStamp?) -> String {
        "\(file.inode):\(file.size):\(file.mtime)" + (wal.map { "/\($0.size):\($0.mtime)" } ?? "")
    }
}

/// `tinybar-cli history`: what the Antigravity reader finds, without a store.
public enum HistoryReaders {
    public static func summaries() -> [(String, [String])] {
        let roots = GeminiHistory.conversationsRoots()
        let databases = roots.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
                .filter { $0.hasSuffix(".db") }
                .map { root.appendingPathComponent($0).path }
        }.sorted()
        var byModel: [String: (count: Int, tokens: TokenCounts)] = [:]
        var seen = Set<String>()
        var unreadable: [String] = []
        for path in databases {
            guard let reading = GeminiHistory.read(database: URL(fileURLWithPath: path), from: 0) else {
                unreadable.append(path)
                continue
            }
            for row in reading.rows where seen.insert(row.key).inserted {
                var entry = byModel[row.record.model] ?? (0, TokenCounts())
                entry.count += 1
                entry.tokens += row.record.tokens
                byModel[row.record.model] = entry
            }
        }
        let lines = byModel.sorted { $0.value.tokens.total > $1.value.tokens.total }.map { model, e in
            "\(model): \(e.count) responses, \(e.tokens.total) tokens (in \(e.tokens.input), out \(e.tokens.output), cache r/w \(e.tokens.cacheRead)/\(e.tokens.cacheWrite))"
        }
        return [("Antigravity (\(databases.count) databases in \(roots.map(\.path).joined(separator: ", ")))", lines + unreadable.map { "unreadable: \($0)" })]
    }
}
