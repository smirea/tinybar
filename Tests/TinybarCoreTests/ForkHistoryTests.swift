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
       "gemini-4-argon":{"cost":{"input":4,"output":20}}
     }}}
    """#
    let table = try PriceTable.parse(Data(json.utf8), fetchedAt: nil)
    #expect(table.price(provider: .gemini, model: "claude-sonnet-4-6")?.input == 3)
    #expect(table.price(provider: .gemini, model: "gemini-3.1-pro")?.output == 12)
    #expect(table.price(provider: .gemini, model: "gemini-4-neon")?.output == 15)
    #expect(table.price(provider: .gemini, model: "gemini-4-hydrogen-tiered")?.output == 7.5)
    #expect(table.price(provider: .gemini, model: "gemini-4-argon-trial")?.output == 20)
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
    #expect(summary.unpricedModels == ["claude-9-future", "gemini-5-small"])
}
