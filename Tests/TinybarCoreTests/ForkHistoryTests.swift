import Foundation
@testable import TinybarCore
import Testing

@Test func antigravityPricesEachModelFromItsMakersTable() throws {
    let json = #"""
    {"anthropic":{"models":{"claude-sonnet-4-6":{"cost":{"input":3,"output":15}}}},
     "google":{"models":{
       "gemini-3.1-pro-preview":{"cost":{"input":2,"output":12}},
       "gemini-4-neon":{"cost":{"input":3,"output":15}},
       "gemini-4-hydrogen":{"cost":{"input":1.5,"output":7.5}},
       "gemini-4-argon":{"cost":{"input":4,"output":20}},
       "gemini-helium":{"cost":{"input":1.5,"output":7.5}}
     }}}
    """#
    let table = try PriceTable.parse(Data(json.utf8), fetchedAt: nil)
    #expect(table.price(provider: .gemini, model: "claude-sonnet-4-6")?.input == 3)
    #expect(table.price(provider: .gemini, model: "gemini-3.1-pro")?.output == 12)
    #expect(table.price(provider: .gemini, model: "gemini-4-neon")?.output == 15)
    #expect(table.price(provider: .gemini, model: "gemini-4-hydrogen-tiered")?.output == 7.5)
    #expect(table.price(provider: .gemini, model: "gemini-4-argon-trial")?.output == 20)
    #expect(table.price(provider: .gemini, model: "gemini-4-helium")?.output == 7.5)
    #expect(table.price(provider: .gemini, model: "gemini-4-helium-minimal")?.output == 7.5)
    #expect(table.price(provider: .gemini, model: "gemini-5-helium") == nil)
    #expect(table.price(provider: .gemini, model: "gemini-5-unknown") == nil)
}

@Test func usageSummaryListsModelsMissingApiPricing() throws {
    let json = #"{"google":{"models":{"gemini-4-neon":{"cost":{"input":3,"output":15}}}}}"#
    let table = try PriceTable.parse(Data(json.utf8), fetchedAt: nil)
    let now = Date()
    let today = DayKey.string(for: now)
    let rows = [
        DailyUsage(day: today, provider: .gemini, model: "gemini-4-neon", project: "/p", tokens: TokenCounts(input: 1000, output: 0)),
        DailyUsage(day: today, provider: .gemini, model: "gemini-5-small", project: "/p", tokens: TokenCounts(input: 200, output: 0)),
        DailyUsage(day: today, provider: .claude, model: "claude-9-future", project: "/p", tokens: TokenCounts(input: 500, output: 0)),
        DailyUsage(day: today, provider: .grok, model: "grok-9", project: "/p", tokens: TokenCounts(input: 900, output: 0), reportedCost: nil),
    ]
    let summary = UsageSummary.build(rows: rows, range: .today, prices: table, now: now)
    #expect(summary.unpricedModels == ["grok-9", "claude-9-future", "gemini-5-small"])
}

@Test func grokPricesOnlyTheTokensItsCLIDidNotReport() throws {
    let json = #"{"xai":{"models":{"grok-4.7":{"cost":{"input":2,"output":6}}}},"anthropic":{"models":{"claude-opus-5-5":{"cost":{"input":5,"output":25}}}}}"#
    let table = try PriceTable.parse(Data(json.utf8), fetchedAt: nil)
    let mixed = DailyUsage(day: "2026-12-09", provider: .grok, model: "grok-4.7", project: "/p",
                           tokens: TokenCounts(input: 3_000_000, output: 0), reportedCost: 10,
                           reportedTokens: TokenCounts(input: 1_000_000, output: 0))
    #expect(table.cost(mixed) == 14)
    #expect(!table.isPartlyPriced(mixed))
    let build = DailyUsage(day: "2026-12-09", provider: .grok, model: "grok-4.7", project: "/p", tokens: TokenCounts(input: 1_000_000, output: 0))
    #expect(table.cost(build) == 2)
    #expect(table.price(provider: .grok, model: "claude-opus-5-5")?.input == 5, "Grok Build serves other makers' models")
    #expect(table.price(provider: .grok, model: "grok-4.7-build-fast") == nil, "a Build variant isn't priced as its base model")
    var unknown = mixed
    unknown.model = "grok-composer-2.5-fast"
    #expect(table.cost(unknown) == 10 && table.isPartlyPriced(unknown))
}

@Test func grokBuildTurnsCountOnceAcrossForksResumesAndSubagents() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    func session(_ id: String, _ turns: [String]) throws {
        let dir = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try #"{"workspacePaths":["/repo"]}"#.write(to: dir.appendingPathComponent("meta.json"), atomically: true, encoding: .utf8)
        try #"{"sessionId":"\#(id)","turns":[\#(turns.joined(separator: ","))]}"#
            .write(to: dir.appendingPathComponent("usage.json"), atomically: true, encoding: .utf8)
    }
    func turn(_ id: String, _ ended: String, input: Int, cached: Int, output: Int, calls: Int = 1) -> String {
        #"{"turnNumber":1,"turnId":"\#(id)","endedAt":"\#(ended)","modelUsage":{"grok-4.7":{"inputTokens":\#(input),"outputTokens":\#(output),"cachedReadTokens":\#(cached),"cacheCreationTokens":0,"modelCalls":\#(calls)}}}"#
    }
    let first = turn("t1", "2026-12-09T14:31:52.719718+00:00", input: 30056, cached: 7680, output: 31)
    // A subagent's usage is its own entry in the parent's file; its own session has no usage.json.
    let child = turn("usage:child:13:0:1796826818300", "2026-12-09T14:33:38.302713+00:00", input: 21249, cached: 7168, output: 26)
    try session("parent", [first, child])
    let store = try UsageStore(path: root.appendingPathComponent("db.sqlite"))
    #expect(try await store.ingestForkHistory(grokBuildRoot: root, hosts: []) == 2)
    // A fork copies the turns with their ids; a resume adds new ones.
    try session("fork", [first, turn("t2", "2026-12-09T14:33:58.535411+00:00", input: 30140, cached: 29952, output: 45, calls: 3)])
    #expect(try await store.ingestForkHistory(grokBuildRoot: root, hosts: []) == 1)
    #expect(try await store.ingestForkHistory(grokBuildRoot: root, hosts: []) == 0)
    // Reopening runs the fork's migrations, which must take these for nothing older.
    let rows = try await UsageStore(path: root.appendingPathComponent("db.sqlite")).daily(since: "0000", provider: .grok)
    let tokens = rows.reduce(TokenCounts()) { var t = $0; t += $1.tokens; return t }
    #expect(tokens.cacheRead == 7680 + 7168 + 29952, "input counts the cached part, which is read once")
    // One turn each: CI's older Swift gives up on type-checking the sum of the three differences.
    let uncached: [Int64] = [30056 - 7680, 21249 - 7168, 30140 - 29952]
    #expect(tokens.input == uncached.reduce(0, +))
    #expect(tokens.output == 31 + 26 + 45)
    #expect(rows.allSatisfy { $0.project == "repo" && $0.model == "grok-4.7" }, "the session's folder is its project")
}

@Test func forkMigrationDropsLegacyAntigravityRowsOnceWithoutTouchingGrokBuild() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("usage.sqlite")
    _ = try UsageStore(path: path)
    let db = try SQLiteDB(path: path.path)
    try db.exec("""
    \(UsageStore.forkHistorySchema)
    INSERT INTO fork_cursor (path, stamp, offset) VALUES ('/Users/me/.gemini/antigravity-cli/conversations/c1.db', '1:2:3', 0);
    INSERT INTO fork_cursor (path, stamp, offset) VALUES ('/Users/me/.grok/agent-host/sessions/s1/usage.json', '4:5:6', 0);
    INSERT INTO fork_record (id, day, provider, model, project, input, output, cache_write, cache_read, machine)
    VALUES (1, '2026-12-09', 'gemini', 'gemini-4-neon', '/p', 100, 10, 0, 0, ''),
           (2, '2026-12-09', 'grok', 'grok-4.7', '/p', 200, 20, 0, 0, '');
    INSERT INTO fork_key (key, record) VALUES ('antigravity:7:r1', 1), ('grok2:t1:grok-4.7', 2);
    INSERT INTO daily_usage (day, provider, model, project, machine, input, output, cache_write, cache_read)
    VALUES ('2026-12-09', 'gemini', 'gemini-4-neon', '/p', '', 100, 10, 0, 0),
           ('2026-12-09', 'grok', 'grok-4.7', '/p', '', 200, 20, 0, 0);
    """)
    let reopened = try UsageStore(path: path)
    #expect(try await reopened.daily(since: "0000", provider: .gemini).isEmpty)
    #expect(try await reopened.daily(since: "0000", provider: .grok).first?.tokens.input == 200)
    #expect(try db.run("SELECT path FROM fork_cursor").compactMap { $0[0].text } == ["/Users/me/.grok/agent-host/sessions/s1/usage.json"])
    // Subsequent opens keep new upstream-ingested Gemini rows intact.
    try db.exec("INSERT INTO daily_usage (day, provider, model, project, machine, input, output, cache_write, cache_read) VALUES ('2026-12-10', 'gemini', 'gemini-4-neon', '/p', '', 300, 30, 0, 0);")
    let again = try UsageStore(path: path)
    #expect(try await again.daily(since: "0000", provider: .gemini).first?.tokens.input == 300)
}
