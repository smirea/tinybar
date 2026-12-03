import Foundation

/// Counts Antigravity's history into the same daily rows as Claude Code's and Codex's logs
/// (ADR 0017). Kept apart from `UsageStore.swift` so the daily rebase onto upstream stays clean;
/// `ingestAll` calls in once.
extension UsageStore {
    /// `fork_cursor`: each read database's stamp. `fork_record`: what was counted for each response,
    /// so a later, fuller read of the same one adds only the difference. `fork_key`: every id a
    /// response is known by. Stores from before upstream read Grok also have its rows here, and a
    /// `cost_micros` column, both left unused.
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
        cache_read INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS fork_record_day ON fork_record (day);
    CREATE TABLE IF NOT EXISTS fork_key (key TEXT PRIMARY KEY, record INTEGER NOT NULL) WITHOUT ROWID;
    """

    /// Reads what changed since the last call. A database that can't be read is left for the next
    /// one and doesn't stop the others. Returns the responses added.
    @discardableResult
    func ingestForkHistory(antigravityRoots: [URL] = AntigravityHistory.conversationRoots()) throws -> Int {
        try db.exec(Self.forkHistorySchema)
        var added = 0
        for path in AntigravityHistory.databases(in: antigravityRoots) {
            guard let stamp = Self.stamp(path) else { continue }
            let key = Self.stampKey(stamp, Self.stamp(path + "-wal"))
            guard try forkCursor(path)?.stamp != key, let records = AntigravityHistory.read(database: path) else { continue }
            try db.transaction {
                added += try count(records, provider: .gemini)
                try saveForkCursor(path, stamp: key, offset: 0)
            }
        }
        return added
    }

    /// Adds each record, or what it holds beyond the copy already counted. Returns the new ones.
    private func count(_ records: [HistoryRecord], provider: ProviderID) throws -> Int {
        var added = 0
        for record in records {
            let quoted = record.keys.map { _ in "?" }.joined(separator: ", ")
            let existing = try db.run("SELECT record FROM fork_key WHERE key IN (\(quoted)) LIMIT 1", record.keys.map { .text($0) }).first?.first?.int
            if let id = existing, let row = try db.run(
                "SELECT day, model, project, input, output, cache_write, cache_read FROM fork_record WHERE id = ?", [.int(id)]).first
            {
                let had = TokenCounts(input: row[3].int, output: row[4].int, cacheWrite: row[5].int, cacheRead: row[6].int)
                let now = TokenCounts(
                    input: max(had.input, record.tokens.input), output: max(had.output, record.tokens.output),
                    cacheWrite: max(had.cacheWrite, record.tokens.cacheWrite), cacheRead: max(had.cacheRead, record.tokens.cacheRead))
                if now != had {
                    try addTokens(day: row[0].text ?? "", provider: provider, model: row[1].text ?? "", project: row[2].text ?? "",
                                  { var d = now; d += -had; return d }())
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
            INSERT INTO fork_record (day, provider, model, project, input, output, cache_write, cache_read)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(day), .text(provider.rawValue), .text(model), .text(project), .int(record.tokens.input), .int(record.tokens.output),
                  .int(record.tokens.cacheWrite), .int(record.tokens.cacheRead)])
            guard let id = try db.run("SELECT last_insert_rowid()").first?.first?.int else { continue }
            for key in record.keys { try db.run("INSERT OR IGNORE INTO fork_key (key, record) VALUES (?, ?)", [.text(key), .int(id)]) }
            try addTokens(day: day, provider: provider, model: model, project: project, record.tokens)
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

    /// A database's WAL holds its newest rows, so it is part of the database's stamp.
    private static func stampKey(_ file: FileStamp, _ wal: FileStamp?) -> String {
        "\(file.inode):\(file.size):\(file.mtime)" + (wal.map { "/\($0.size):\($0.mtime)" } ?? "")
    }
}

/// `tinybar-cli history`: what the Antigravity reader finds, without a store.
public enum HistoryReaders {
    public static func summaries() -> [(String, [String])] {
        let roots = AntigravityHistory.conversationRoots()
        let databases = AntigravityHistory.databases(in: roots)
        var records: [HistoryRecord] = []
        var unreadable: [String] = []
        for path in databases {
            if let r = AntigravityHistory.read(database: path) { records += r } else { unreadable.append(path) }
        }
        var byModel: [String: (count: Int, tokens: TokenCounts)] = [:]
        var seen = Set<String>()
        for r in records where r.keys.allSatisfy({ !seen.contains($0) }) {
            r.keys.forEach { seen.insert($0) }
            var entry = byModel[r.model] ?? (0, TokenCounts())
            entry.count += 1
            entry.tokens += r.tokens
            byModel[r.model] = entry
        }
        let lines = byModel.sorted { $0.value.tokens.total > $1.value.tokens.total }.map { model, e in
            "\(model): \(e.count) responses, \(e.tokens.total) tokens (in \(e.tokens.input), out \(e.tokens.output), cache r/w \(e.tokens.cacheRead)/\(e.tokens.cacheWrite))"
        }
        return [("Antigravity (\(databases.count) databases in \(roots.map(\.path).joined(separator: ", ")))", lines + unreadable.map { "unreadable: \($0)" })]
    }
}
