import Foundation

extension UsageStore {
    /// `machine` is a `RemoteHosts` host, or empty for this Mac.
    private static let dailyUsageSchema = """
    CREATE TABLE IF NOT EXISTS daily_usage (
        day TEXT NOT NULL,
        provider TEXT NOT NULL,
        model TEXT NOT NULL,
        project TEXT NOT NULL,
        machine TEXT NOT NULL DEFAULT '',
        input INTEGER NOT NULL DEFAULT 0,
        output INTEGER NOT NULL DEFAULT 0,
        cache_write INTEGER NOT NULL DEFAULT 0,
        cache_read INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, provider, model, project, machine)
    ) WITHOUT ROWID;
    """

    /// The fork's columns and clean-ups, checked on every open after upstream's own migrations, so the
    /// fork never needs a schema version of its own that upstream's next one would collide with.
    static func migrateFork(_ db: SQLiteDB) throws {
        func hasColumn(_ table: String, _ column: String) throws -> Bool {
            try db.run("PRAGMA table_info(\(table))").contains { $0[1].text == column }
        }
        if try !hasColumn("claude_message", "machine") {
            try db.exec("ALTER TABLE claude_message ADD COLUMN machine TEXT NOT NULL DEFAULT ''")
        }
        if try !hasColumn("daily_usage", "machine") {
            // Keeps which machine each row's logs are on (`RemoteHosts`). Rows so far say this Mac
            // until `assignMachines` reads the other machines' logs again.
            try db.exec("""
            ALTER TABLE daily_usage RENAME TO daily_usage_old;
            ALTER TABLE daily_long_context RENAME TO daily_long_context_old;
            \(dailyUsageSchema)
            \(longContextSchema)
            INSERT INTO daily_usage (day, provider, model, project, input, output, cache_write, cache_read)
            SELECT day, provider, model, project, input, output, cache_write, cache_read FROM daily_usage_old;
            INSERT INTO daily_long_context (day, provider, model, project, band, input, output, cache_write, cache_read)
            SELECT day, provider, model, project, band, input, output, cache_write, cache_read FROM daily_long_context_old;
            DROP TABLE daily_usage_old;
            DROP TABLE daily_long_context_old;
            INSERT OR IGNORE INTO meta (key, value)
            SELECT 'machines_limit:' || path, CAST(offset AS TEXT) FROM file_cursor WHERE path LIKE '\(RemoteLogs.prefix)%';
            """)
        }
        try db.exec("""
        INSERT OR IGNORE INTO meta (key, value)
        SELECT 'machines', 'done' WHERE NOT EXISTS (SELECT 1 FROM meta WHERE key GLOB 'machines_limit:*');
        \(grokHistorySchema)
        """)
        if try !hasColumn("grok_record", "machine") {
            try db.exec("ALTER TABLE grok_record ADD COLUMN machine TEXT NOT NULL DEFAULT ''")
        }
        if try db.run("SELECT 1 FROM sqlite_master WHERE name = 'fork_cursor'").isEmpty == false,
           try db.run("SELECT 1 FROM fork_cursor WHERE path LIKE '%/updates.jsonl' LIMIT 1").isEmpty == false
        {
            // The fork read Grok's 1.x logs itself before upstream did. Its rows are all the Grok this store
            // has, so they go, and upstream's reader counts the logs again from the start. Grok Build 2.0's
            // records (fork ADR 5) are in `fork_record` too, but never come with an `updates.jsonl` cursor.
            try db.exec("""
            DELETE FROM daily_usage WHERE provider = 'grok';
            DELETE FROM daily_long_context WHERE provider = 'grok';
            DELETE FROM fork_key WHERE record IN (SELECT id FROM fork_record WHERE provider = 'grok');
            DELETE FROM fork_record WHERE provider = 'grok';
            DELETE FROM fork_cursor WHERE path LIKE '%/updates.jsonl';
            """)
        }
        if try db.run("SELECT 1 FROM sqlite_master WHERE name = 'fork_cursor'").isEmpty == false,
           try db.run("SELECT 1 FROM fork_cursor WHERE path LIKE '%.db' LIMIT 1").isEmpty == false
        {
            // The fork read Antigravity's databases itself before upstream did (ADR 0017). Its rows are
            // all the Gemini this store has, so they go, and upstream's reader counts the databases again
            // (local and remote) from the start without double-counting.
            try db.exec("""
            DELETE FROM daily_usage WHERE provider = 'gemini';
            DELETE FROM daily_long_context WHERE provider = 'gemini';
            DELETE FROM fork_key WHERE record IN (SELECT id FROM fork_record WHERE provider = 'gemini');
            DELETE FROM fork_record WHERE provider = 'gemini';
            DELETE FROM fork_cursor WHERE path LIKE '%.db';
            DELETE FROM gemini_cursor;
            DELETE FROM gemini_response;
            """)
        }
    }
}
